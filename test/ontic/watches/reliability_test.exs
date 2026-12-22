defmodule Ontic.Watches.ReliabilityTest do
  use Ontic.RuntimeCase, async: true

  @moduletag :runtime

  alias Ontic.{FakeHarness, Repo, Threads, Tools, ToolsHelpers}
  alias Ontic.Jobs.{WatchReaper, WatchTick}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Watches.{Deliver, Governance, Watch}

  setup do
    put_env(Ontic.Watches, ready: true)
    :ok
  end

  defp create!(session, args) do
    assert {:ok, %{watch: %{id: id}}} =
             Tools.call(ToolsHelpers.ctx(session), "watches.create", args)

    Repo.get!(Watch, id)
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "F11: replacing a timer by dedupe_key cancels its job and aborts mid-flight dispatch", %{
    seeded: s,
    log: log
  } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    pm = Repo.get!(Session, id)

    old =
      create!(pm, %{
        "label" => "Old backstop",
        "delay_seconds" => 60,
        "dedupe_key" => "ji2-takeover-backstop"
      })

    # Simulate replacement right before old's mid-flight delivery dispatches.
    replacement =
      create!(pm, %{
        "label" => "New backstop",
        "delay_seconds" => 2400,
        "dedupe_key" => "ji2-takeover-backstop"
      })

    assert Repo.reload!(old).status == :cancelled
    assert Repo.reload!(old).end_reason == :replaced
    assert Repo.reload!(replacement).status == :active

    # Even if an old WatchTick had already claimed `old` before replacement,
    # prepare_delivery re-checks FOR UPDATE and aborts delivery.
    prepare = fn sid, pid -> Governance.prepare_delivery(old, sid, pid, old.next_run_at) end
    assert {:error, :stopped} = Deliver.watch(old, "Watch stale", "watch-#{old.id}-1", prepare)
    assert [] = Inbox.message_ids(id)
    assert FakeHarness.prompts(log) == []
  end

  @tag spec: "ontic.runtime.session.req.watch_wake"
  test "Deliver refuses process-less non-ended sessions after Recovery instead of black-holing",
       %{
         seeded: s
       } do
    put_env(Ontic.Watches, ready: true, recovery_ready: true)
    pm = ToolsHelpers.session!(s.pm, status: :running)
    watch = create!(pm, %{"label" => "Check", "delay_seconds" => 60})

    # No live process exists for `pm.id` and Recovery is already ready:
    # Deliver must NOT silently queue into pm's dead inbox and mark the timer :done.
    assert :failed_delivery = WatchTick.run(watch.id, watch.next_run_at)
    assert %{status: :active, runs_count: 0, consecutive_errors: 1} = Repo.reload!(watch)
    assert [] = Inbox.waiting(pm.id)
  end

  @tag spec: "ontic.tools.watches"
  test "WatchReaper-paused watches are visible in watches.list and cancellable by the agent", %{
    seeded: s
  } do
    {:ok, thread} = Threads.create(s.triage, %{title: "Quiet"}, by: :owner)
    now = DateTime.utc_now()
    week = DateTime.add(now, -7, :day)
    pm = ToolsHelpers.session!(s.pm, thread_id: thread.id, last_visit_at: week)

    watch = create!(pm, %{"label" => "Stale check", "interval_seconds" => 60})

    watch
    |> Ecto.Changeset.change(quiet_since: week, quiet_streak: 4)
    |> Repo.update!()

    assert 1 == WatchReaper.reap(now)
    assert Repo.reload!(watch).status == :paused

    assert {:ok, %{watches: [listed]}} = Tools.call(ToolsHelpers.ctx(pm), "watches.list", %{})
    assert listed.id == watch.id
    assert listed.status == :paused

    assert {:ok, %{status: "cancelled"}} =
             Tools.call(ToolsHelpers.ctx(pm), "watches.cancel", %{"id" => watch.id})

    assert Repo.reload!(watch).status == :cancelled
  end
end
