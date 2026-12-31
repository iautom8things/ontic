defmodule Ontic.Jobs.WatchTickTest do
  # A watch's run reaches its target's newest session through an Oban job
  # (ontic.runtime.session.req.watch_wake): it wakes an idle-reaped chat
  # with no harness schedule held, collapses runs a sleeping Mac missed,
  # backs off failed deliveries, waits for Recovery and worker slots, and
  # ends with the owner's End session, a stopped worker or an archived thread.
  # A harness's own schedules run beside them
  # (ontic.runtime.floor.own_schedules_run).
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{FakeHarness, Repo, Runtime, Threads, Tools, ToolsHelpers}
  alias Ontic.Jobs.WatchTick
  alias Ontic.Runtime.{Gate, Inbox}
  alias Ontic.Runtime.Gate.Normalize
  alias Ontic.Sessions.Session
  alias Ontic.Watches.{Deliver, Governance, Reconcile, Watch}

  setup do
    put_env(Ontic.Watches, ready: true)
    :ok
  end

  defp create!(session, args) do
    assert {:ok, %{watch: %{id: id}}} =
             Tools.call(ToolsHelpers.ctx(session), "watches.create", args)

    Repo.get!(Watch, id)
  end

  # The watch's run is due now, as if its time had come.
  defp due!(%Watch{id: id}, at \\ DateTime.utc_now()) do
    Repo.update_all(from(w in Watch, where: w.id == ^id), set: [next_run_at: at])

    Repo.update_all(
      from(j in Oban.Job,
        where: j.worker == "Ontic.Jobs.WatchTick" and fragment("?->>'watch_id' = ?", j.args, ^id)
      ),
      set: [scheduled_at: at]
    )

    Repo.get!(Watch, id)
  end

  defp tick!, do: Oban.drain_queue(queue: :watches, with_scheduled: DateTime.utc_now())

  defp waiting_jobs(%Watch{id: id}) do
    Repo.all(
      from j in Oban.Job,
        where:
          j.worker == "Ontic.Jobs.WatchTick" and j.state in ["available", "scheduled"] and
            fragment("?->>'watch_id' = ?", j.args, ^id)
    )
  end

  defp watch_row!(session, attrs) do
    now = DateTime.utc_now()

    Repo.insert!(
      struct!(
        Watch,
        Map.merge(
          %{
            domain: :work,
            kind: :interval,
            target_type: :agent,
            target_id: session.agent_id,
            created_by_agent_id: session.agent_id,
            created_by_session_id: session.id,
            max_runs: 10,
            interval_seconds: 60,
            expires_at: DateTime.add(now, 3600),
            next_run_at: now,
            label: "Check"
          },
          attrs
        )
      )
    )
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "a crash retry reuses only today's reservation", %{seeded: s} do
    put_env(:watch_daily_cap, 1)
    pm = ToolsHelpers.session!(s.pm)
    now = DateTime.utc_now()
    midnight = Governance.midnight(now)
    reserved = %{next_run_at: now, reserved: true, budget_until: midnight, budget_count: 1}
    same = watch_row!(pm, reserved)
    stale = watch_row!(pm, %{reserved | budget_until: DateTime.add(midnight, -1, :day)})
    assert :delivered = WatchTick.run(same.id, now)
    assert %{reserved: false, budget_count: 1} = Repo.reload!(same)
    assert :deferred = WatchTick.run(stale.id, now)

    assert %{held: :budget, reserved: false, budget_count: 0, next_run_at: at} =
             Repo.reload!(stale)

    assert at == Enum.min([DateTime.add(now, 300), midnight], DateTime)
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "cancelling a crashed tick frees the last wake without waiting for its retry", %{seeded: s} do
    put_env(:watch_daily_cap, 1)
    pm = ToolsHelpers.session!(s.pm)
    watch = create!(pm, %{"label" => "Crashed", "interval_seconds" => 60})
    now = watch.next_run_at
    assert {:ok, :ok} = Repo.transaction(fn -> Governance.reserve(watch, now) end)
    assert %{reserved: true, budget_count: 1} = Repo.reload!(watch)
    assert [_] = waiting_jobs(watch)

    assert {:ok, %{status: :cancelled, reserved: false, budget_count: 0}} =
             Ontic.Watches.cancel(pm, watch.id, now)

    assert [] = waiting_jobs(watch)
    other = watch_row!(pm, %{next_run_at: now})
    assert :delivered = WatchTick.run(other.id, now)
  end

  defp executing_watch!(pm) do
    watch = create!(pm, %{"label" => "Executing", "interval_seconds" => 60})
    now = watch.next_run_at
    [job] = waiting_jobs(watch)

    job =
      job
      |> Ecto.Changeset.change(state: "executing", attempted_at: now, attempt: 1)
      |> Repo.update!()

    assert {:ok, :ok} = Repo.transaction(fn -> Governance.reserve(watch, now) end)
    {watch, job}
  end

  defp stop_during_delivery!(pm) do
    put_env(:watch_daily_cap, 1)
    {watch, _job} = executing_watch!(pm)
    now = watch.next_run_at

    assert {:ok, %{status: :cancelled, reserved: true, budget_count: 1}} =
             Ontic.Watches.cancel_by_owner(watch.id, now)

    other = watch_row!(pm, %{next_run_at: now, expires_at: nil})
    assert :deferred = WatchTick.run(other.id, now)
    assert Repo.reload!(other).held == :budget
    {watch, other, now}
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "Stop releases the last slot only after the executing delivery fails", %{seeded: s} do
    pm = ToolsHelpers.session!(s.pm)
    {watch, other, now} = stop_during_delivery!(pm)
    WatchTick.record(watch.id, 1, :failed, now)
    assert %{status: :cancelled, reserved: false, budget_count: 0} = Repo.reload!(watch)
    due!(other, now)
    assert :delivered = WatchTick.run(other.id, now)
    assert [%{message_id: id}] = Inbox.waiting(pm.id)
    assert id == "watch-#{other.id}-1"
  end

  defp stalled_watch!(s, opts \\ [], check) do
    put_env(Ontic.Watches, ready: true)
    put_env(:watch_daily_cap, 1)
    put_env(Runtime, watch_timeout: 25)
    id = start!(s.pm, opts)
    await_event(id, {:session_started, _})
    watch = create!(Repo.get!(Session, id), %{"label" => "Stalled", "interval_seconds" => 60})
    now = watch.next_run_at
    pid = Runtime.whereis(id)
    :ok = :sys.suspend(pid)

    try do
      assert :deferred = WatchTick.run(watch.id, now)
      assert %{reserved: true, budget_count: 1, consecutive_errors: 0} = Repo.reload!(watch)
      assert [] = Inbox.message_ids(id)
      assert [%{scheduled_at: at}] = waiting_jobs(watch)
      assert at == DateTime.add(now, 60)
      check.(watch, now, pid)
    after
      if Runtime.whereis(id) == pid, do: :sys.resume(pid)
    end

    {watch, id, now}
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "a stalled recipient holds the only slot until its late acceptance is recovered", %{
    seeded: s,
    log: log
  } do
    {watch, id, now} =
      stalled_watch!(s, fn watch, now, _pid ->
        other = watch_row!(Repo.get!(Session, watch.created_by_session_id), %{expires_at: nil})
        # This one is no repeating watch, so its calls have the general limit.
        put_env(Runtime, watch_timeout: 25, call_timeout: 25)
        assert :deferred = WatchTick.run(other.id, now)
        put_env(Runtime, watch_timeout: 25)
        assert Repo.reload!(other).held == :budget
        assert :deferred = WatchTick.run(watch.id, DateTime.add(now, 60))
        assert %{reserved: true, budget_count: 1, runs_count: 0} = Repo.reload!(watch)
        send(self(), {:other_watch, other})
      end)

    assert_received {:other_watch, other}

    message_id = "watch-#{watch.id}-1"
    assert eventually(fn -> message_id in Inbox.message_ids(id) end)
    assert :delivered = WatchTick.run(watch.id, Repo.reload!(watch).next_run_at)
    assert %{reserved: false, runs_count: 1, budget_count: 1} = Repo.reload!(watch)
    due!(other, now)
    assert :deferred = WatchTick.run(other.id, now)
    assert Repo.reload!(other).held == :budget

    assert eventually(fn ->
             Enum.count(
               FakeHarness.prompts(log),
               &(&1["session"] == id and &1["text"] =~ "Stalled")
             ) == 1
           end)
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "a wake its sender never dispatched is freed once the recipient answers", %{seeded: s} do
    put_env(Ontic.Watches, ready: true)
    put_env(:watch_daily_cap, 2)
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    session = Repo.get!(Session, id)

    # The sender commits the recipient, then stops before it sends.
    pending! = fn label ->
      watch = create!(session, %{"label" => label, "interval_seconds" => 60})
      {:ok, :ok} = Repo.transaction(fn -> Governance.reserve(watch, watch.next_run_at) end)
      pid = Runtime.whereis(id)
      assert :ok = Governance.prepare_delivery(Repo.reload!(watch), id, pid, watch.next_run_at)
      Repo.reload!(watch)
    end

    retried = pending!.("Retried")
    # Without an answer the wake stays pending. An answer for another run is none.
    assert %{"id" => ^id} = recipient = Governance.pending_session(retried, nil, nil)
    assert ^recipient = Governance.pending_session(retried, nil, {1, recipient})
    assert Governance.drained(retried.id) == {0, recipient}
    assert :failed_delivery = WatchTick.run(retried.id, retried.next_run_at)
    assert %{reserved: false, budget_count: 0} = Repo.reload!(retried)

    stopped = pending!.("Stopped")

    assert {:ok, %{status: :cancelled, reserved: false, budget_count: 0}} =
             Ontic.Watches.cancel_by_owner(stopped.id)

    assert [] = Inbox.message_ids(id)
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "an active retry records a delivered run without messaging a replacement session", %{
    seeded: s
  } do
    put_env(:watch_daily_cap, 1)
    original = ToolsHelpers.session!(s.pm)
    watch = watch_row!(original, %{runs_count: 2, quiet_streak: 9, backoff: :x1_5})
    now = watch.next_run_at
    assert {:ok, :ok} = Repo.transaction(fn -> Governance.reserve(watch, now) end)
    message_id = "watch-#{watch.id}-3"
    assert :ok = Deliver.watch(watch, "Watch accepted", message_id)
    assert [^message_id] = Inbox.message_ids(original.id)

    # Mark the inbox row actually delivered before the original session ended.
    Repo.update_all(
      from(r in Inbox.Row, where: r.session_id == ^original.id and r.message_id == ^message_id),
      set: [delivered_at: now]
    )

    original
    |> Ecto.Changeset.change(status: :ended, end_reason: :finished, ended_at: now)
    |> Repo.update!()

    replacement = ToolsHelpers.session!(s.pm)
    assert Deliver.newest({:agent, s.pm.id}).id == replacement.id
    assert :delivered = WatchTick.run(watch.id, now)
    assert [] = Inbox.message_ids(replacement.id)

    assert %{runs_count: 3, reserved: false, budget_count: 1, quiet_streak: 10} =
             Repo.reload!(watch)

    assert [%{scheduled_at: at}] = waiting_jobs(watch)
    assert at == DateTime.add(now, 406)
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "a retry ignores an undelivered inbox row stranded on an ended session and wakes the replacement",
       %{seeded: s} do
    put_env(:watch_daily_cap, 1)
    original = ToolsHelpers.session!(s.pm)
    watch = watch_row!(original, %{runs_count: 2})
    now = watch.next_run_at
    assert {:ok, :ok} = Repo.transaction(fn -> Governance.reserve(watch, now) end)
    message_id = "watch-#{watch.id}-3"
    assert :ok = Deliver.watch(watch, "Watch stranded", message_id)
    assert [^message_id] = Inbox.message_ids(original.id)

    # Original ended without delivering the queued inbox row (delivered_at remains nil).
    original
    |> Ecto.Changeset.change(status: :ended, end_reason: :crashed, ended_at: now)
    |> Repo.update!()

    refute Governance.accepted?(Repo.reload!(watch))

    replacement = ToolsHelpers.session!(s.pm)
    assert :delivered = WatchTick.run(watch.id, now)
    assert [^message_id] = Inbox.message_ids(replacement.id)
  end

  @tag spec: "ontic.schedules.req.stop_watches"
  test "Keep expires a paused watch past its deadline without scheduling it", %{seeded: s} do
    pm = ToolsHelpers.session!(s.pm)
    watch = watch_row!(pm, %{status: :paused})
    assert :ok = Ontic.Jobs.WatchReaper.keep(watch.id, watch.expires_at)
    assert %{status: :expired, end_reason: :expired} = Repo.reload!(watch)
    assert waiting_jobs(watch) == []
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "backoff watches slow on quiet wakes up to max_interval_seconds while backoff none stays steady",
       %{seeded: s} do
    pm = ToolsHelpers.session!(s.pm)

    steady = create!(pm, %{"label" => "Steady", "interval_seconds" => 60, "backoff" => "none"})
    assert Ontic.Watches.wait(%{steady | quiet_streak: 5000}, 5000) == 60
    refute WatchTick.text(steady, 1, false) =~ "watches_check_in"
    steady_now = Repo.reload!(steady).next_run_at
    assert :delivered = WatchTick.run(steady.id, steady_now)
    assert Repo.reload!(steady).quiet_streak == 0

    w =
      create!(pm, %{
        "label" => "Periodic",
        "interval_seconds" => 60,
        "backoff" => "1.5x",
        "max_interval_seconds" => 1_800
      })

    assert WatchTick.text(w, 1, false) =~ "watches_check_in"

    for {seconds, run} <- Enum.with_index([90, 135, 203, 304], 1) do
      now = Repo.reload!(w).next_run_at
      assert :delivered = WatchTick.run(w.id, now)
      row = Repo.reload!(w)
      assert row.quiet_streak == run
      assert DateTime.diff(row.next_run_at, now) == seconds
      turn = Ontic.Runtime.Records.open_turn(pm.id)
      turn |> Ecto.Changeset.change(watch_id: w.id, watch_run: run) |> Repo.update!()

      if run == 3 do
        assert {:ok, _} =
                 Tools.call(ToolsHelpers.ctx(pm), "watches_check_in", %{"result" => "quiet"})

        assert Repo.reload!(w).quiet_streak == 3
      end
    end

    # Quiet exponential backoff engages on the 10th consecutive quiet wake.
    assert Ontic.Watches.wait(%{w | quiet_streak: 9}, 4) == 203
    assert Ontic.Watches.wait(%{w | quiet_streak: 10}, 4) == 406
    assert Ontic.Watches.wait(%{w | quiet_streak: 5000}, 5000) == 1_800

    assert {:ok, _} =
             Tools.call(ToolsHelpers.ctx(pm), "watches.check_in", %{"result" => "changed"})

    row = Repo.reload!(w)
    assert row.quiet_streak == 0 and is_nil(row.quiet_since)
    assert DateTime.diff(row.next_run_at, row.last_run_at) == 60
    assert [%{scheduled_at: at}] = waiting_jobs(w)
    assert at == row.next_run_at
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "a quota refund frees the only wake at the competing watch's scheduled retry", %{seeded: s} do
    put_env(:watch_daily_cap, 1)
    now = ~U[2026-12-13 15:00:00.000000Z]
    pm = ToolsHelpers.session!(s.pm)
    constrained = watch_row!(pm, %{next_run_at: now, expires_at: nil})
    healthy = watch_row!(pm, %{next_run_at: now, expires_at: nil})

    assert {:ok, :ok} = Repo.transaction(fn -> Governance.reserve(constrained, now) end)
    assert %{reserved: true, budget_count: 1} = Repo.reload!(constrained)
    assert :deferred = WatchTick.run(healthy.id, now)
    assert %{held: :budget, next_run_at: retry_at} = Repo.reload!(healthy)
    assert retry_at == DateTime.add(now, 60)
    assert [%{scheduled_at: ^retry_at}] = waiting_jobs(healthy)

    assert :failed_delivery = WatchTick.record(constrained.id, 1, :failed, now)
    assert %{reserved: false, budget_count: 0} = Repo.reload!(constrained)
    assert :delivered = WatchTick.run(healthy.id, retry_at)
    assert %{held: nil, runs_count: 1, budget_count: 1} = Repo.reload!(healthy)
    assert [%{text: text}] = Inbox.waiting(pm.id)
    assert text =~ "waited for the owner's limit of wakes a day"
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "wakes have no daily limit until the owner sets one, and are counted all the same", %{
    seeded: s
  } do
    pm = ToolsHelpers.session!(s.pm)
    now = ~U[2026-12-13 15:00:00.000000Z]
    midnight = Governance.midnight(now)
    busy = watch_row!(pm, %{next_run_at: now, budget_until: midnight, budget_count: 5_000})
    assert :delivered = WatchTick.run(busy.id, now)
    assert Governance.wakes_today(Repo.reload!(busy), now) == 5_001
    assert Governance.most_wakes_today(now) == 5_001

    due!(busy, now)
    put_env(:watch_daily_cap, 5_001)
    assert :deferred = WatchTick.run(busy.id, now)
    assert %{held: :budget, next_run_at: at} = Repo.reload!(busy)

    # A higher limit counts at the next look, with no wait for midnight.
    put_env(:watch_daily_cap, 5_002)
    assert :delivered = WatchTick.run(busy.id, at)
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "the daily limit is scoped per target, skips timers and releases at midnight", %{seeded: s} do
    put_env(:watch_daily_cap, 1)
    pm = ToolsHelpers.session!(s.pm)
    other = ToolsHelpers.session!(Ontic.Agents.get("chief-of-staff"))
    a = watch_row!(pm, %{})
    same_target = watch_row!(pm, %{expires_at: nil})
    other_target = watch_row!(other, %{expires_at: nil})
    timer = create!(pm, %{"label" => "Timer", "delay_seconds" => 1})
    now = timer.next_run_at
    assert :delivered = WatchTick.run(a.id, now)
    # Another target is NOT starved by pm hitting its per-target daily cap.
    assert :delivered = WatchTick.run(other_target.id, now)
    # A second interval watch on the SAME target IS held.
    assert :deferred = WatchTick.run(same_target.id, now)
    assert :delivered = WatchTick.run(timer.id, now)
    assert %{held: :budget, runs_count: 0, next_run_at: at} = Repo.reload!(same_target)
    midnight = Governance.midnight(now)
    assert at == Enum.min([DateTime.add(now, 300), midnight], DateTime)
    assert :delivered = WatchTick.run(same_target.id, midnight)
    assert Enum.any?(Inbox.waiting(pm.id), &(&1.text =~ "limit of wakes a day"))
    assert is_nil(Repo.reload!(same_target).held)
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "nightly pause needs both a quiet week and a week without a visit", %{seeded: s} do
    {:ok, thread} = Threads.create(s.triage, %{title: "Unopened"}, by: :owner)
    now = DateTime.utc_now()
    week = DateTime.add(now, -7, :day)
    pm = ToolsHelpers.session!(s.pm, thread_id: thread.id, last_visit_at: now)

    w =
      watch_row!(pm, %{
        target_type: :thread,
        target_id: thread.id,
        quiet_since: week,
        quiet_streak: 4
      })

    alias Ontic.Jobs.WatchReaper
    assert 0 == WatchReaper.reap(now)
    pm |> Ecto.Changeset.change(last_visit_at: week) |> Repo.update!()

    recent =
      watch_row!(pm, %{
        target_type: :thread,
        target_id: thread.id,
        quiet_since: DateTime.add(week, 1)
      })

    assert 0 == WatchReaper.reap(DateTime.add(now, -1))
    assert 1 == WatchReaper.reap(now)
    assert 0 == WatchReaper.reap(now)
    assert Repo.reload!(recent).status == :active
    assert Repo.reload!(w).status == :paused
    assert :skipped == WatchTick.run(w.id, now)
    assert :ok == WatchReaper.keep(w.id, now)
    assert {:error, :not_paused} == WatchReaper.keep(w.id, now)
    assert %{quiet_since: nil, status: :active} = Repo.reload!(w)
    assert [_] = waiting_jobs(w)
  end

  defp seconds_from_now(at), do: DateTime.diff(at, DateTime.utc_now())

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "an idle-reaped chat wakes for its watch's run, holding no harness schedule",
       %{seeded: s, log: log} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    watch = create!(Repo.get!(Session, id), %{"label" => "PR 2141", "interval_seconds" => 60})

    {_pid, ref} = monitor!(id)
    :ok = Runtime.end_session(id, :idle)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert Repo.get!(Session, id).end_reason == :idle

    due!(watch)
    assert %{success: 1} = tick!()

    resumed = Runtime.lookup({:chat, s.pm.id})
    assert is_binary(resumed) and resumed != id

    assert eventually(fn ->
             Enum.any?(
               FakeHarness.prompts(log),
               &(&1["session"] == resumed and &1["text"] =~ ~s(Watch "PR 2141": run 1.))
             )
           end)

    watch_id = watch.id
    assert %{watch_id: ^watch_id, watch_run: 1} = Ontic.Runtime.Records.last_turn(resumed)
    assert :sys.get_state(Runtime.whereis(resumed)).core.crons == %{recurring: 0, once: 0}
    assert %Watch{runs_count: 1, status: :active} = Repo.get!(Watch, watch.id)
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "a Mac that slept through ten runs wakes the session once, and the next run counts from then",
       %{seeded: s} do
    pm = ToolsHelpers.session!(s.pm)
    watch = create!(pm, %{"label" => "Deploy", "interval_seconds" => 60})
    due!(watch, DateTime.add(DateTime.utc_now(), -600))

    assert %{success: 1} = tick!()
    assert [%{text: text}] = Inbox.waiting(pm.id)
    assert text =~ ~s(Watch "Deploy": run 1.)

    watch = Repo.get!(Watch, watch.id)
    assert watch.runs_count == 1
    assert_in_delta seconds_from_now(watch.next_run_at), 60, 5
    assert [%{scheduled_at: at}] = waiting_jobs(watch)
    assert at == watch.next_run_at
  end

  # A timer whose time passed `seconds` ago, as after a long sleep of the machine.
  defp late_timer!(session, seconds) do
    timer = create!(session, %{"label" => "Backstop", "delay_seconds" => 60})
    due = DateTime.add(DateTime.utc_now(), -seconds)

    timer
    |> Ecto.Changeset.change(expires_at: DateTime.add(due, 3600))
    |> Repo.update!()
    |> due!(due)
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "a timer that is hours late still runs once and says how late it is", %{seeded: s} do
    pm = ToolsHelpers.session!(s.pm)
    timer = late_timer!(pm, 3 * 3600 + 5 * 60)

    # The boot and the sweep leave it alone, and the tick runs it.
    Reconcile.boot(before: DateTime.utc_now())
    Reconcile.sweep(DateTime.utc_now())
    assert %{success: 1} = tick!()
    Reconcile.sweep(DateTime.utc_now())
    tick!()

    assert [%{text: text}] = Inbox.waiting(pm.id)
    assert text =~ "It is 3 hours late."
    assert %{status: :done, runs_count: 1} = Repo.reload!(timer)
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "a timer on time says nothing about being late", %{seeded: s} do
    pm = ToolsHelpers.session!(s.pm)
    due!(create!(pm, %{"label" => "Soon", "delay_seconds" => 60}))
    tick!()
    assert [%{text: text}] = Inbox.waiting(pm.id)
    refute text =~ "late"
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "a timer goes on trying after four failures, and the owner hears when nobody took it", %{
    seeded: s
  } do
    pm = ToolsHelpers.session!(s.pm)
    due = DateTime.utc_now()

    timer =
      watch_row!(pm, %{
        kind: :timer,
        max_runs: 1,
        interval_seconds: nil,
        target_type: :worker,
        target_id: "bw-nobody",
        expires_at: DateTime.add(due, 3600),
        consecutive_errors: 3
      })

    assert WatchTick.run(timer.id, due) == :failed_delivery
    assert %{status: :active, next_run_at: at} = Repo.reload!(timer)
    assert_in_delta seconds_from_now(at), 900, 5

    timer
    |> Repo.reload!()
    |> Ecto.Changeset.change(expires_at: DateTime.add(due, 3600 - 25 * 3600))
    |> Repo.update!()

    due!(timer)
    assert WatchTick.run(timer.id, DateTime.utc_now()) == :failed_delivery
    assert %{status: :failed} = Repo.reload!(timer)

    assert [%{summary: summary}] =
             Ontic.Pending.open_for(:report, "message_id", "watch-#{timer.id}")

    assert summary =~ "Check"
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "a wake that falls into an update waits without counting as a failure", %{seeded: s} do
    pm = ToolsHelpers.session!(s.pm)
    timer = due!(create!(pm, %{"label" => "Backstop", "delay_seconds" => 60}))
    state = Ontic.TestTmp.dir!("watch-drain")
    put_env(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, state))
    File.touch!(Ontic.Ops.Quiet.drain_file())

    assert WatchTick.run(timer.id, DateTime.utc_now()) == :deferred
    assert %{status: :active, consecutive_errors: 0} = Repo.reload!(timer)
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "a retried run starts one turn, and its last run says so", %{seeded: s} do
    pm = ToolsHelpers.session!(s.pm)
    watch = watch_row!(pm, %{max_runs: 1, stop_condition: "the PR merged"})
    text = WatchTick.text(watch, 1, true)
    assert text =~ "This is its last run"
    assert text =~ "Stop when: the PR merged. Once that holds, call watches_cancel"
    refute Inbox.command?(text)

    assert :ok = Deliver.watch(watch, text, "watch-#{watch.id}-1")
    assert :ok = Deliver.watch(watch, text, "watch-#{watch.id}-1")
    assert length(Inbox.waiting(pm.id)) == 1

    assert WatchTick.run(watch.id, DateTime.utc_now()) == :delivered

    assert %Watch{status: :done, end_reason: :max_runs, runs_count: 1} =
             Repo.get!(Watch, watch.id)

    assert length(Inbox.waiting(pm.id)) == 1
    assert waiting_jobs(watch) == []
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "failed deliveries wait 60, 180 and 600 seconds, and the fourth fails the watch",
       %{seeded: s} do
    pm = ToolsHelpers.session!(s.pm)
    put_env(:watch_daily_cap, 1)
    watch = watch_row!(pm, %{target_type: :worker, target_id: "bw-nobody"})

    for {wait, errors} <- [{60, 1}, {180, 2}, {600, 3}] do
      assert WatchTick.run(watch.id, DateTime.utc_now()) == :failed_delivery
      watch = Repo.get!(Watch, watch.id)
      assert watch.consecutive_errors == errors
      assert_in_delta seconds_from_now(watch.next_run_at), wait, 5
      due!(watch)
    end

    assert WatchTick.run(watch.id, DateTime.utc_now()) == :failed_delivery
    assert %Watch{status: :failed, end_reason: :errors} = Repo.get!(Watch, watch.id)

    other = watch_row!(pm, %{})
    assert :delivered = WatchTick.run(other.id, other.next_run_at)
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "ticks snooze until Recovery reconciles watches, which requeues what the stopped VM left",
       %{seeded: s} do
    pm = ToolsHelpers.session!(s.pm)
    stranded = due!(create!(pm, %{"label" => "Stranded", "interval_seconds" => 60}))
    jobless = create!(pm, %{"label" => "Jobless", "interval_seconds" => 60})

    overdue =
      watch_row!(pm, %{
        expires_at: DateTime.add(DateTime.utc_now(), -5),
        reserved: true,
        budget_count: 2
      })

    put_env(Ontic.Watches, ready: false)
    assert %{snoozed: 1} = tick!()

    [job] = waiting_jobs(stranded)
    before = DateTime.utc_now()

    Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
      set: [state: "executing", attempted_at: DateTime.add(before, -60), attempt: 1]
    )

    Repo.delete_all(
      from j in Oban.Job, where: fragment("?->>'watch_id' = ?", j.args, ^jobless.id)
    )

    assert %{expired: 1, requeued: [requeued], inserted: inserted} =
             Reconcile.boot(before: before)

    assert requeued == job.id
    assert jobless.id in inserted and overdue.id not in inserted
    assert %{status: :expired, reserved: false, budget_count: 1} = Repo.reload!(overdue)
    assert [%{scheduled_at: at}] = waiting_jobs(jobless)
    assert at == jobless.next_run_at

    put_env(Ontic.Watches, ready: true)
    assert %{success: 1} = tick!()
    assert Repo.get!(Watch, stranded.id).runs_count == 1
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "The owner's End session and an archived thread end their watches", %{seeded: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    watch = create!(Repo.get!(Session, id), %{"label" => "Later", "delay_seconds" => 600})

    {_pid, ref} = monitor!(id)
    :ok = Runtime.end_session(id)
    assert_receive {:DOWN, ^ref, :process, _, _}
    assert %Watch{status: :cancelled, end_reason: :ended_by_owner} = Repo.get!(Watch, watch.id)
    assert waiting_jobs(watch) == []

    {:ok, thread} = Threads.create(s.triage, %{title: "Side thread"}, by: :owner)
    pm = ToolsHelpers.session!(s.pm, %{thread_id: thread.id})
    in_thread = create!(pm, %{"label" => "Thread check", "delay_seconds" => 600})
    assert {in_thread.target_type, in_thread.target_id} == {:thread, thread.id}

    {:ok, _} = Threads.archive(thread)
    assert Repo.get!(Watch, in_thread.id).end_reason == :thread_archived
  end

  @tag spec: "ontic.runtime.floor.own_schedules_run"
  test "a program's own timers and loops run in every mode, and the agent reads what outlives them" do
    for mode <- [:ask, :run_free, :gate_answered],
        tool <- ~w(CronCreate ScheduleWakeup schedule scheduler_create) do
      context = Gate.context(worktree: "/tmp", mode: mode)
      call = Normalize.call(%{"tool" => tool, "input" => %{"cron" => "*/5 * * * *"}}, context)
      assert :allow = Gate.classify(call, context)
      assert Gate.schedule_hint(tool) =~ "watches_create"
    end
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "a busy chat keeps a queued personal timer after its profile is marked work", %{
    seeded: s,
    log: log
  } do
    profile = {:claude, "team"}
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, profile, :personal)
    id = start!(s.pm, harness: :claude, profile: "team")
    say!(id, "busy", "!hang")
    await_status(id, :running)
    watch = create!(Repo.get!(Session, id), %{"label" => "Private visit", "delay_seconds" => 60})
    assert :ok = Deliver.watch(watch, "Private visit", "timer")
    assert :ok = Deliver.watch(%{watch | domain: :work}, "Work update", "work")
    assert [private, _] = Inbox.waiting(id)
    assert private.attachments["watch_domain"] == "personal"

    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, profile, :work)
    :ok = Runtime.stop_turn(id)
    assert eventually(fn -> Inbox.waiting(id) == [] end)

    assert eventually(fn ->
             Enum.map(FakeHarness.prompts(log), & &1["id"]) == ["busy", "timer", "work"]
           end)

    assert Repo.reload!(private).delivered_at
  end

  @tag spec: "ontic.domains.req.owner_any_login"
  test "a live chat hears its personal timer after its profile is marked work", %{
    seeded: seeded,
    log: log
  } do
    profile = {:claude, "team"}
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, profile, :personal)
    id = start!(seeded.pm, harness: :claude, profile: "team")
    await_event(id, {:session_started, _})
    watch = create!(Repo.get!(Session, id), %{"label" => "Private visit", "delay_seconds" => 60})
    assert watch.domain == :personal
    {:ok, _} = Ontic.Domains.set_profile_domain(:owner, profile, :work)
    assert Deliver.live({:agent, seeded.pm.id}) == id
    assert :delivered = WatchTick.run(watch.id, watch.next_run_at)
    assert eventually(fn -> FakeHarness.prompts(log) != [] end)
  end

  @tag spec: "ontic.runtime.session.req.restart"
  test "restart preserves a watch until End session on the replacement", %{seeded: s} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    watch = create!(Repo.get!(Session, id), %{"label" => "Later", "delay_seconds" => 600})
    :ok = Runtime.restart_session(id)
    await_status(id, :ended)
    assert Repo.reload!(watch).status == :active
    assert waiting_jobs(watch) != []
    next = start!(s.pm)
    await_event(next, {:session_started, _})
    :ok = Runtime.end_session(next)
    await_status(next, :ended)
    assert Repo.reload!(watch).status == :cancelled
  end
end
