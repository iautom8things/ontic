defmodule Ontic.Jobs.ReliabilitySweepTest do
  use Ontic.RuntimeCase, async: true
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :runtime

  import Ecto.Query

  alias Ontic.{House, PrWatcher, Repo, Schedules, Threads, Tools, ToolsHelpers}

  alias Ontic.Jobs.{
    PrWatchPoll,
    ReliabilitySweep,
    ScheduleTick,
    SnoozeWake,
    WatchReaper,
    WatchTick,
    WatchUsage
  }

  alias Ontic.Runtime.Inbox
  alias Ontic.Schedules.{Reconcile, Run}
  alias Ontic.Watches.Watch

  setup do
    put_env(Ontic.Watches, ready: true)
    :ok
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "ReliabilitySweep heals jobless watches (freeing reserved slots), schedules, PR polls, snoozes, and interrupted house runs",
       %{seeded: s} do
    now =
      DateTime.utc_now()
      |> then(fn t ->
        # A run that began ten minutes ago must still be one of today's.
        last_midnight = DateTime.add(Ontic.Watches.Governance.midnight(t), -1, :day)
        if DateTime.diff(t, last_midnight) < 700, do: DateTime.add(t, 900), else: t
      end)

    pm = ToolsHelpers.session!(s.pm)

    # 1. Jobless active watch with stranded reserved: true
    {:ok, %{watch: %{id: watch_id}}} =
      Tools.call(ToolsHelpers.ctx(pm), "watches.create", %{
        "label" => "Stranded",
        "interval_seconds" => 60
      })

    watch =
      Repo.get!(Watch, watch_id)
      |> Ecto.Changeset.change(
        reserved: true,
        budget_count: 1,
        budget_until: Ontic.Watches.Governance.midnight(now)
      )
      |> Repo.update!()

    # 2. Enabled schedule missing its ScheduleTick job
    {:ok, schedule} =
      Schedules.create(
        %{
          "name" => "Hourly check",
          "prompt" => "Check status.",
          "agent_id" => s.pm.id,
          "cron" => "0 * * * *",
          "delivery" => "main_chat"
        },
        now
      )

    # 3. Active PR watch missing its PrWatchPoll job
    {:ok, _pr_watch} = PrWatcher.watch_worker("bw-sweep-1", "octocat/ontic", 99, now)

    # 4. Overdue snoozed thread missing its SnoozeWake job
    {:ok, thread} = Threads.create(s.triage, %{title: "Snoozed"}, by: :owner)

    thread
    |> Ecto.Changeset.change(snoozed_until: DateTime.add(now, -120))
    |> Repo.update!()

    # 5. Stale interrupted House.Run placeholder burning daily cap
    Repo.insert!(%House.Run{
      task: "name_thread",
      subject_id: thread.id,
      harness: :claude,
      model: "haiku",
      profile: "personal",
      error: "The run did not finish.",
      inserted_at: DateTime.add(now, -600)
    })

    assert House.runs_today(now) == 1

    # Wipe every Oban job to simulate discarded/lost self-scheduling chains.
    Repo.delete_all(Oban.Job)

    report = ReliabilitySweep.run(now)

    assert watch.id in report.watches.inserted
    assert watch.id in report.watches.released
    assert %{reserved: false, budget_count: 0} = Repo.reload!(watch)
    assert schedule.id in report.schedules.scheduled
    assert "personal-account" in report.pr_accounts
    assert thread.id in report.snoozes
    assert report.house.reconciled_runs == 1
    assert House.runs_today(now) == 0

    assert_enqueued(worker: WatchTick, args: %{"watch_id" => watch.id})
    assert_enqueued(worker: WatchReaper)
    assert_enqueued(worker: WatchUsage)
    assert_enqueued(worker: ScheduleTick, args: %{"schedule_id" => schedule.id})
    assert_enqueued(worker: PrWatchPoll, args: %{"account" => "personal-account"})
    assert_enqueued(worker: SnoozeWake, args: %{"thread_id" => thread.id})
  end

  @tag spec: "ontic.schedules.req.tick"
  test "ScheduleTick reclaims unfinished runs after crash, retries transient errors, and does not wedge on completed unique state",
       %{seeded: s} do
    now =
      DateTime.utc_now()
      |> then(fn t ->
        # A run that began ten minutes ago must still be one of today's.
        last_midnight = DateTime.add(Ontic.Watches.Governance.midnight(t), -1, :day)
        if DateTime.diff(t, last_midnight) < 700, do: DateTime.add(t, 900), else: t
      end)

    pm = ToolsHelpers.session!(s.pm)

    {:ok, schedule} =
      Schedules.create(
        %{
          "name" => "Resilient routine",
          "prompt" => "Check board.",
          "agent_id" => s.pm.id,
          "cron" => "0 * * * *",
          "delivery" => "main_chat"
        },
        now
      )

    # 1. Simulate crash after claim inserted an unfinished Run (finished_at: nil) and moved next_run_at.
    slot_at = %{DateTime.add(now, -60) | microsecond: {0, 6}}
    run_id = Ecto.UUID.generate(version: 7)

    run =
      Repo.insert!(%Run{
        id: run_id,
        schedule_id: schedule.id,
        trigger: :scheduled,
        scheduled_for: slot_at,
        status: :failed,
        error: "Delivery pending.",
        message_id: Run.message_id(run_id),
        started_at: slot_at,
        finished_at: nil
      })

    boot = Reconcile.boot(now: now, before: now)
    assert run.id in boot.reclaimed

    # Running the reclaimed tick delivers with the exact same run/message_id and marks :sent.
    assert :sent == ScheduleTick.run(schedule.id, Schedules.slot(slot_at), "scheduled", now)
    reloaded = Repo.get!(Run, run.id)
    assert reloaded.status == :sent
    assert reloaded.finished_at != nil
    assert reloaded.error == nil
    assert [%{message_id: mid}] = Inbox.waiting(pm.id)
    assert mid == run.message_id

    # 2. Transient delivery error on non-final Oban attempt returns {:error, reason} for retry,
    #    keeping finished_at nil so the retry reclaims the same run idempotently.
    put_env(Ontic.Watches, ready: true, recovery_ready: true)
    manual_id = Ecto.UUID.generate(version: 7)
    manual_slot = "manual-" <> manual_id

    # pm has no live GenServer process and recovery_ready is true -> transient :not_live
    job = %Oban.Job{
      args: %{"schedule_id" => schedule.id, "slot" => manual_slot, "trigger" => "manual"},
      attempt: 1,
      max_attempts: 3
    }

    assert {:error, :not_live} = ScheduleTick.perform(job)
    pending_manual = Repo.get!(Run, manual_id)
    assert pending_manual.status == :failed
    assert pending_manual.finished_at == nil

    # Retry succeeds once session is deliverable (final or non-final attempt).
    put_env(Ontic.Watches, ready: true, recovery_ready: false)
    assert {:ok, :sent} = ScheduleTick.perform(%{job | attempt: 2})
    settled_manual = Repo.get!(Run, manual_id)
    assert settled_manual.status == :sent
    assert settled_manual.finished_at != nil

    # 3. Completed Oban job for the same slot does not block re-enqueueing (no :completed in unique states).
    Repo.insert!(%Oban.Job{
      worker: inspect(ScheduleTick),
      queue: "watches",
      state: "completed",
      args: %{
        "schedule_id" => schedule.id,
        "slot" => Schedules.slot(schedule.next_run_at),
        "trigger" => "scheduled"
      },
      scheduled_at: schedule.next_run_at,
      attempted_at: now,
      completed_at: now
    })

    Oban.cancel_all_jobs(
      from j in Oban.Job,
        where: j.worker == ^inspect(ScheduleTick) and j.state in ["available", "scheduled"]
    )

    assert {:ok, %Oban.Job{id: job_id}} = Schedules.enqueue_confirmed(schedule)
    assert is_integer(job_id)
  end
end
