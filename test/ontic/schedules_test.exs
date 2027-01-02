defmodule Ontic.SchedulesTest do
  # The owner's routines (ontic.schedules): a save checks, screens and asks
  # the domain rule; one tick waits per routine; a slot runs once and
  # reaches the agent as the owner's own routine; pause, delete and Undo move
  # the tick; boot runs a recent missed slot once and records an old one,
  # and a tick that waited through the outage is held to the same rule.
  use Ontic.RuntimeCase, async: true, group: :logins

  @moduletag :runtime

  import Ecto.Query

  use Oban.Testing, repo: Ontic.Repo

  alias Ontic.{Agents, Attention, Domains, Projects, Repo, Schedules, ToolsHelpers}
  alias Ontic.Jobs.ScheduleTick
  alias Ontic.Runtime.Inbox
  alias Ontic.Schedules.{Cadence, Reconcile, Run, Schedule}

  setup do
    put_env(Ontic.Watches, ready: true)
    :ok
  end

  defp attrs(agent, extra \\ %{}) do
    Map.merge(
      %{
        "name" => "Morning brief",
        "prompt" => "Summarize what changed overnight.",
        "agent_id" => agent.id,
        "cron" => "30 8 * * 1-5",
        "delivery" => "main_chat"
      },
      extra
    )
  end

  defp create!(agent, extra \\ %{}) do
    assert {:ok, schedule} = Schedules.create(attrs(agent, extra))
    schedule
  end

  defp ticks(%Schedule{id: id}) do
    Repo.all(
      from j in Oban.Job,
        where:
          j.worker == "Ontic.Jobs.ScheduleTick" and j.state in ["available", "scheduled"] and
            fragment("?->>'schedule_id' = ?", j.args, ^id),
        order_by: j.id
    )
  end

  # Oban runs the routine's waiting tick as its slot comes; the run's status.
  defp run!(%Schedule{} = schedule) do
    schedule = Repo.reload!(schedule)
    assert %{success: 1} = Oban.drain_queue(queue: :watches, with_scheduled: schedule.next_run_at)
    [%Run{status: status} | _] = Schedules.runs(schedule.id)
    status
  end

  # A work project of this test's own with a lead on the Triage PM's
  # work profile, so its domain can move without touching seed rows.
  defp own_project!(s) do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Sched #{u}", slug: "sched-#{u}", domain: :work})

    v = Agents.current_version(s.pm)

    {:ok, %{agent: lead}} =
      Agents.create(:owner, %{
        slug: "sched-pm-#{u}",
        name: "Sched PM",
        kind: :chat,
        project_id: project.id,
        harness: v.harness,
        model: v.model,
        profile: v.profile,
        permission: v.permission,
        tools: v.tools
      })

    {project, lead}
  end

  # Behind Projects' back, as if the rule's inputs moved after the save.
  defp move_to_personal!(project) do
    {:ok, _} =
      Ontic.Ledger.transact({:system, :fixture}, "test moves a project", fn _change ->
        {:ok,
         Repo.update_all(from(p in Projects.Project, where: p.id == ^project.id),
           set: [domain: :personal]
         )}
      end)
  end

  @tag spec: "ontic.schedules.req.save"
  test "a routine saves with its first tick, its text screened, on a login the owner turned on",
       %{seeded: s} do
    now = DateTime.utc_now()
    assert {:ok, schedule} = Schedules.create(attrs(s.pm), now)

    assert schedule.project_id == s.triage.id and schedule.domain == :work
    assert DateTime.compare(schedule.next_run_at, Cadence.next("30 8 * * 1-5", now)) == :eq

    assert [%{args: args, queue: "watches", scheduled_at: at}] = ticks(schedule)

    assert args == %{
             "schedule_id" => schedule.id,
             "slot" => Schedules.slot(at),
             "trigger" => "scheduled"
           }

    assert at == schedule.next_run_at

    assert {:ok, _every_minute} =
             Schedules.update(schedule, %{"cron" => "* * * * *"}, now)

    assert {:error, %Ecto.Changeset{} = cs} =
             Schedules.create(attrs(s.pm, %{"cron" => "0 0 30 2 *"}))

    assert {"That schedule never comes" <> _, _} = cs.errors[:cron]

    ToolsHelpers.use_secrets(impl: Ontic.FoundSecrets)
    flagged = attrs(s.pm, %{"prompt" => "Use ghp_abc to read it"})
    assert {:error, {:secret, :prompt, "This prompt looks like" <> _}} = Schedules.create(flagged)
    assert {:ok, kept} = Schedules.create(flagged, now, allow_secret: true)

    # A text that did not change is not asked about again.
    assert {:ok, _renamed} = Schedules.update(kept, %{"name" => "Fetch"}, now)

    ToolsHelpers.unfinished_secrets()
    assert {:error, {:secret, :name, text}} = Schedules.create(attrs(s.pm))
    assert text == "Ontic could not check this name for secrets."

    ToolsHelpers.use_secrets(impl: Ontic.Secrets.Clean)
    {project, lead} = own_project!(s)
    move_to_personal!(project)
    assert {:ok, %{domain: :personal}} = Schedules.create(attrs(lead))

    pick = Ontic.Agents.current_version(lead)
    {:ok, _} = Domains.set_profile_disabled(:owner, {pick.harness, pick.profile}, true)
    assert {:error, {:refused, text}} = Schedules.create(attrs(lead))
    assert text =~ "Sched PM can't run this routine."
    assert text =~ "is disabled"
    assert Repo.aggregate(Schedule, :count) == 3
  end

  @tag spec: "ontic.schedules.req.tick"
  @tag spec: "ontic.schedules.req.framing"
  test "a slot runs once as the owner's routine, moves to the next slot, and Run now moves nothing",
       %{seeded: s} do
    pm = ToolsHelpers.session!(s.pm)
    schedule = create!(s.pm)
    slot = Schedules.slot(schedule.next_run_at)

    assert run!(schedule) == :sent
    assert [%{text: text}] = Inbox.waiting(pm.id)

    assert text ==
             ~s([Ontic: Owner's routine "Morning brief", sent on schedule.]\n\n) <>
               "Summarize what changed overnight."

    refute text =~ "Not from Owner"

    moved = Repo.reload!(schedule)
    assert DateTime.compare(moved.next_run_at, schedule.next_run_at) == :gt
    assert [%{args: %{"slot" => next_slot}}] = ticks(moved)
    assert next_slot == Schedules.slot(moved.next_run_at)

    # The same slot again sends nothing: the routine moved on, and the
    # index holds one run per slot.
    assert ScheduleTick.run(schedule.id, slot, "scheduled", DateTime.utc_now()) == :discarded

    assert {0, _} =
             Repo.insert_all(
               Run,
               [
                 %{
                   id: Ecto.UUID.generate(),
                   schedule_id: schedule.id,
                   trigger: :scheduled,
                   scheduled_for: schedule.next_run_at,
                   status: :sent,
                   message_id: "sched-again",
                   started_at: DateTime.utc_now(),
                   inserted_at: DateTime.utc_now(),
                   updated_at: DateTime.utc_now()
                 }
               ],
               on_conflict: :nothing
             )

    assert {:ok, %Oban.Job{args: %{"slot" => "manual-" <> _ = manual}}} = Schedules.run_now(moved)
    assert ScheduleTick.run(schedule.id, manual, "manual", DateTime.utc_now()) == :sent

    assert [_, %{text: "[Ontic: Owner's routine \"Morning brief\", run manually.]" <> _}] =
             Inbox.waiting(pm.id)

    assert Repo.reload!(schedule).next_run_at == moved.next_run_at

    assert [
             %{status: :sent, trigger: :manual} = manual_run,
             %{status: :sent, trigger: :scheduled}
           ] =
             Schedules.runs(schedule.id)

    # Two went out, and the slot that came again is none.
    assert %{runs_count: 2, runs_since: nil} = Repo.reload!(schedule)

    # A retried tick reuses the run's message id, so it starts no second turn.
    assert manual_run.message_id == Run.message_id(manual_run.id)
  end

  @tag spec: "ontic.schedules.req.tick"
  test "a prompt refused while Ontic drains for an update waits and arrives once", %{seeded: s} do
    dir = Ontic.TestTmp.dir!("routine-drain")
    put_env(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, dir))
    schedule = create!(s.pm)
    {:ok, %{args: args}} = Schedules.run_now(schedule)
    job = %Oban.Job{args: args, attempt: 3, max_attempts: 3}

    File.touch!(Ontic.Ops.Quiet.drain_file())
    assert {:snooze, 30} = ScheduleTick.perform(job)
    assert [%{finished_at: nil} = run] = Schedules.runs(schedule.id)
    # It still goes out by itself, so Home has no failure.
    home = &Attention.state(cards: [], agents: false, fleet: false, now: &1).failed_routines
    assert home.(DateTime.utc_now()) == []
    # One whose job is lost does not stay unseen.
    assert [_lost] = home.(DateTime.add(DateTime.utc_now(), 61, :minute))

    File.rm!(Ontic.Ops.Quiet.drain_file())
    assert {:ok, :sent} = ScheduleTick.perform(job)
    assert [%{status: :sent, session_id: session_id}] = Schedules.runs(schedule.id)
    assert Inbox.message_ids(session_id) == [run.message_id]
    assert Repo.reload!(schedule).runs_count == 1
  end

  @tag spec: "ontic.schedules.req.lifecycle"
  test "pause, resume, delete and Undo move the waiting tick", %{seeded: s} do
    schedule = create!(s.pm)

    assert {:ok, paused} = Schedules.set_enabled(schedule, false)
    assert paused.next_run_at == nil and ticks(paused) == []
    refute Schedule.waiting?(paused)

    assert {:ok, resumed} = Schedules.set_enabled(paused, true)
    assert [_tick] = ticks(resumed)
    assert Schedule.waiting?(resumed)

    assert {:ok, deleted} = Schedules.delete(resumed)
    assert deleted.deleted_at != nil and ticks(deleted) == []
    refute Schedule.waiting?(deleted)
    assert Schedules.list() == []

    assert {:ok, restored} = Schedules.restore(schedule.id)
    assert restored.deleted_at == nil and restored.next_run_at != nil
    assert [_tick] = ticks(restored)
    assert [%{id: id}] = Schedules.list()
    assert id == schedule.id
  end

  @tag spec: "ontic.schedules.req.boot"
  test "boot runs a slot missed by two hours once, records an older one, and prunes old deletes",
       %{seeded: s} do
    now = DateTime.utc_now()
    recent = create!(s.pm, %{"name" => "Recent"})
    old = create!(s.pm, %{"name" => "Old"})
    gone = create!(s.pm, %{"name" => "Gone"})
    {:ok, _} = Schedules.delete(gone, DateTime.add(now, -2 * 86_400))

    # The Mac was off: no tick waits, and the slots passed.
    Oban.cancel_all_jobs(from j in Oban.Job, where: j.worker == "Ontic.Jobs.ScheduleTick")

    for {schedule, late} <- [{recent, 3600}, {old, 5 * 3600}] do
      Repo.update_all(from(x in Schedule, where: x.id == ^schedule.id),
        set: [next_run_at: DateTime.add(now, -late)]
      )
    end

    result = Reconcile.boot(now: now, before: now)
    assert result.pruned == 1 and Schedules.get(gone.id) == nil
    assert result.caught_up == [recent.id]
    assert result.missed == [old.id]

    assert [%{scheduled_at: at}] = ticks(recent)
    assert DateTime.diff(now, at) in 3599..3601

    assert [%Run{status: :skipped, error: "Missed while this machine was off"}] =
             Schedules.runs(old.id)

    old = Repo.reload!(old)
    assert DateTime.compare(old.next_run_at, now) == :gt
    assert [_tick] = ticks(old)

    # A second boot finds every routine on a tick and catches nothing up.
    assert %{caught_up: [], missed: []} = Reconcile.boot(now: now, before: now)
  end

  @tag spec: "ontic.schedules.req.maintenance"
  test "maintenance reads the running crontab, the newest nightly dump and the protocol check" do
    assert Schedules.maintenance() == []

    dir = Ontic.TestTmp.dir!("sched-backups")
    # Postgres and SQLite builds each read their own kind.
    for kind <- ["dump", "db"], do: File.write!(Path.join(dir, "nightly-2026-12-09.#{kind}"), "")
    File.write!(Path.join(dir, "notes.txt"), "")

    plugins = crontab_plugins()
    assert [backup, protocol, refresh] = Schedules.maintenance(plugins: plugins, backups_dir: dir)
    assert %{name: "Nightly backup", cron: "30 3 * * *", status: :done} = backup
    assert %DateTime{} = backup.at
    assert %{name: "Claude protocol check", cron: "50 3 * * *"} = protocol
    assert %{name: "Home refresh", cron: "*/5 * * * *", status: nil} = refresh

    assert Schedules.cadence(refresh.cron) == "Every 5 minutes"
    assert Schedules.cadence(backup.cron) == "Daily at 3:30\u00A0AM"
    Ontic.Stamp.configure(%{"clock" => "24"})
    assert Schedules.cadence(backup.cron) == "Daily at 03:30"
  end

  @tag spec: "ontic.schedules.req.backup_catch_up"
  test "a nightly backup over 26 hours old reads as stuck, and a start queues one" do
    dir = Ontic.TestTmp.dir!("sched-old-backups")
    opts = [plugins: crontab_plugins(), backups_dir: dir]

    age = fn hours ->
      for kind <- ["dump", "db"] do
        path = Path.join(dir, "nightly-2026-12-09.#{kind}")
        File.write!(path, "")
        File.touch!(path, System.os_time(:second) - hours * 3600)
      end
    end

    age.(25)
    assert [%{status: :done, error: nil} | _] = Schedules.maintenance(opts)
    :ok = Schedules.catch_up_backup(opts)
    refute_enqueued(worker: Ontic.Jobs.Backup)

    age.(27)
    assert [%{status: :stuck, error: error} | _] = Schedules.maintenance(opts)
    assert error == "The newest backup is over a day old."

    # A second restart finds the first one's job.
    :ok = Schedules.catch_up_backup(opts)
    :ok = Schedules.catch_up_backup(opts)
    assert [job] = all_enqueued(worker: Ontic.Jobs.Backup)
    assert DateTime.diff(job.scheduled_at, DateTime.utc_now()) in 200..300

    # No crontab, no backup.
    Repo.delete!(job)
    :ok = Schedules.catch_up_backup(plugins: [], backups_dir: dir)
    refute_enqueued(worker: Ontic.Jobs.Backup)
  end

  # The plugins as the running Oban holds them, after Oban.Config renames
  # config/runtime.exs's Oban.Plugins.Cron.
  defp crontab_plugins do
    %Oban.Config{plugins: plugins} =
      Oban.Config.new(
        repo: Repo,
        plugins: [
          Oban.Plugins.Pruner,
          {Oban.Plugins.Cron,
           crontab: [
             {"30 3 * * *", Ontic.Jobs.Backup},
             {"50 3 * * *", Ontic.Jobs.ProtocolCanary},
             {"*/5 * * * *", Ontic.Jobs.AttentionRefresh}
           ]}
        ]
      )

    plugins
  end
end
