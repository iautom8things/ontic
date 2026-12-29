defmodule Ontic.Agents.RestTest do
  # The owner uses the chief of staff of another machine, and the one here rests
  # (ontic.agents.chief_rest).
  # async: false -- the one chief of staff rests, and the linked machine is in the shared store
  use Ontic.RuntimeCase, async: false

  @moduletag :runtime

  alias Ontic.{Agents, Attention, CommandRoutines, Repo, Runtime, Schedules, Tools, ToolsHelpers}
  alias Ontic.Agents.Rest
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Holds.Notify
  alias Ontic.Jobs.{PromiseWake, ScheduleTick, WatchTick}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Watches
  alias Ontic.Watches.Watch
  alias Ontic.Workers.Promise

  setup %{seeded: s} do
    put_env(Ontic.Watches, ready: true)
    # Or Home waits for this machine in every test after these.
    on_exit(fn -> Store.replace([]) end)
    linked!("annex")
    {:ok, chief: s.chief, pm: s.pm}
  end

  defp linked!(name, fields \\ %{}) do
    Store.put(
      Map.merge(
        %{
          name: name,
          ssh_target: nil,
          remote_port: 4848,
          ssh_key_path: nil,
          allowed_domains: [:work],
          enabled: true,
          status: :online,
          last_seen_at: nil,
          snapshot: %{"capabilities" => %{"chief_here" => true}}
        },
        fields
      )
    )
  end

  defp routine!(agent, name) do
    {:ok, schedule} =
      Schedules.create(%{
        "name" => name,
        "prompt" => "Say what changed.",
        "agent_id" => agent.id,
        "cron" => "30 8 * * 1-5",
        "delivery" => "main_chat"
      })

    schedule
  end

  defp command!(agent) do
    {:ok, routine} =
      CommandRoutines.create(%{
        "name" => "Count the tickets",
        "script" => "echo 3",
        "agent_id" => agent.id,
        "cron" => "0 7 * * *"
      })

    routine
  end

  defp watch!(session, fields) do
    now = DateTime.utc_now()

    Repo.insert!(
      struct!(
        Watch,
        Map.merge(
          %{
            domain: :personal,
            kind: :interval,
            target_type: :agent,
            target_id: session.agent_id,
            created_by_agent_id: session.agent_id,
            created_by_session_id: session.id,
            interval_seconds: 600,
            next_run_at: DateTime.add(now, 600),
            label: "Check",
            stop_condition: "never"
          },
          fields
        )
      )
    )
  end

  defp promise!(session, due_at) do
    Repo.insert!(%Promise{
      agent_id: session.agent_id,
      session_id: session.id,
      domain: :personal,
      summary: "Look at the release",
      due_at: due_at
    })
  end

  defp jobs(worker, key, id) do
    Repo.all(
      from j in Oban.Job,
        where: j.worker == ^inspect(worker) and j.state in ["available", "scheduled"]
    )
    |> Enum.filter(&(&1.args[key] == id))
  end

  # Also over a link for work alone.
  defp told_linked_machines? do
    snapshot = OnticWeb.Peer.ReadController.build_snapshot(DateTime.utc_now(), :all, :work)
    snapshot["capabilities"]["chief_here"]
  end

  defp drain!, do: Oban.drain_queue(queue: :watches, with_scheduled: DateTime.utc_now())

  defp sessions(agent),
    do: Repo.aggregate(from(s in Session, where: s.agent_id == ^agent.id), :count)

  @tag spec: "ontic.agents.chief_rest"
  test "the tap pauses what runs, and bringing it back starts that alone", %{chief: chief, pm: pm} do
    session = ToolsHelpers.session!(chief, %{status: :ended, end_reason: :idle})
    brief = routine!(chief, "Morning brief")
    {:ok, off} = chief |> routine!("Old brief") |> Schedules.set_enabled(false)
    others = routine!(pm, "Triage")
    command = command!(chief)
    watch = watch!(session, %{})
    kept = watch!(session, %{status: :paused, label: "Paused before"})

    held = Rest.holds(chief)
    assert [brief.id] == Enum.map(held.schedules, & &1.id)
    assert [command.id] == Enum.map(held.commands, & &1.id)
    assert [watch.id] == Enum.map(held.watches, & &1.id)

    assert {:ok, rested} = Rest.start(:owner, chief, "annex")
    assert rested.archived_at
    assert Rest.machine(rested) == "annex"
    refute Rest.here?()
    refute told_linked_machines?()

    refute Repo.reload!(brief).enabled
    assert Repo.reload!(brief).next_run_at == nil
    assert jobs(ScheduleTick, "schedule_id", brief.id) == []
    refute Repo.reload!(command).enabled
    assert Repo.reload!(watch).status == :paused
    assert jobs(WatchTick, "watch_id", watch.id) == []
    assert Repo.reload!(others).enabled

    # Home asks about the watch the owner left paused, not about the one that rests along.
    rows = Attention.state(cards: [], agents: false, fleet: false).rows
    watches = for %{kind: :paused_watch, data: %{watch: w}} <- rows, do: w.id
    assert kept.id in watches
    refute watch.id in watches

    assert {:ok, back} = Agents.unarchive(:owner, rested)
    assert %{archived_at: nil, rest: nil} = back
    assert Rest.here?()
    assert told_linked_machines?()
    assert %{enabled: true, next_run_at: %DateTime{}} = Repo.reload!(brief)
    assert [_tick] = jobs(ScheduleTick, "schedule_id", brief.id)
    assert Repo.reload!(command).enabled
    assert Repo.reload!(watch).status == :active
    assert [_tick] = jobs(WatchTick, "watch_id", watch.id)
    refute Repo.reload!(off).enabled
    assert Repo.reload!(kept).status == :paused
  end

  @tag spec: "ontic.agents.chief_rest"
  test "what the owner changed while it rested stays so", %{chief: chief} do
    first = routine!(chief, "First")
    second = routine!(chief, "Second")
    {:ok, rested} = Rest.start(:owner, chief, "annex")

    {:ok, _gone} = first |> Repo.reload!() |> Schedules.delete()
    assert [second.id] == Enum.map(Rest.paused(rested).schedules, & &1.id)
    {:ok, _back} = Agents.unarchive(:owner, rested)
    assert %{deleted_at: %DateTime{}, next_run_at: nil} = Repo.reload!(first)
    assert Repo.reload!(second).enabled
  end

  @tag spec: "ontic.agents.chief_rest"
  test "a due routine and a watch that fires start nothing while it rests", %{chief: chief} do
    session = ToolsHelpers.session!(chief, %{status: :ended, end_reason: :idle})
    schedule = routine!(chief, "Morning brief")
    watch = watch!(session, %{})
    slot = Schedules.slot(schedule.next_run_at)
    due = schedule.next_run_at
    {:ok, _rested} = Rest.start(:owner, chief, "annex")
    before = sessions(chief)

    # Both ticks were on their way as the owner tapped.
    assert ScheduleTick.run(schedule.id, slot, "scheduled", due) == :discarded
    assert WatchTick.run(watch.id, DateTime.add(watch.next_run_at, 1)) == :skipped

    # One started by hand says why it did not run.
    manual = "manual-" <> Ecto.UUID.generate(version: 7)
    assert ScheduleTick.run(schedule.id, manual, "manual", due) == :skipped
    assert [%{status: :skipped, error: why}] = Schedules.runs(schedule.id)
    assert why =~ "rests"
    assert why =~ "annex"

    # A watch that its last turn set waits too, and is no failure.
    late = watch!(session, %{next_run_at: DateTime.utc_now(), label: "Set in the last turn"})
    assert WatchTick.run(late.id, DateTime.utc_now()) == :deferred
    assert %{status: :active, consecutive_errors: 0} = Repo.reload!(late)
    assert sessions(chief) == before
  end

  @tag spec: "ontic.agents.chief_rest"
  test "a restart of Ontic wakes nothing that rests", %{chief: chief} do
    session = ToolsHelpers.session!(chief, %{status: :ended, end_reason: :idle})
    schedule = routine!(chief, "Morning brief")
    watch = watch!(session, %{next_run_at: DateTime.add(DateTime.utc_now(), -60)})
    {:ok, rested} = Rest.start(:owner, chief, "annex")
    later = DateTime.add(DateTime.utc_now(), 3 * 86_400)

    Ontic.Watches.Reconcile.boot(now: later)
    Ontic.Schedules.Reconcile.boot(now: later)
    Ontic.Watches.Reconcile.sweep(later)
    Ontic.Agents.Seeds.run!(nil, :home)

    refute Repo.reload!(schedule).enabled
    assert Schedules.runs(schedule.id) == []
    assert Repo.reload!(watch).status == :paused
    assert jobs(WatchTick, "watch_id", watch.id) == []
    assert Rest.machine(Agents.get(rested.id)) == "annex"
  end

  @tag spec: "ontic.agents.chief_rest"
  test "a timer that fell due while it rested runs when it is back", %{chief: chief} do
    session = ToolsHelpers.session!(chief, %{status: :ended, end_reason: :idle})
    past = DateTime.add(DateTime.utc_now(), -7200)

    timer =
      watch!(session, %{
        kind: :timer,
        interval_seconds: nil,
        max_runs: 1,
        expires_at: past,
        next_run_at: past
      })

    {:ok, rested} = Rest.start(:owner, chief, "annex")
    {:ok, _back} = Agents.unarchive(:owner, rested)
    assert Repo.reload!(timer).status == :active
    assert [job] = jobs(WatchTick, "watch_id", timer.id)
    assert DateTime.diff(job.scheduled_at, DateTime.utc_now()) < 5

    # Its end passed hours ago, and still it runs, once.
    assert WatchTick.run(timer.id, DateTime.utc_now()) == :delivered
    assert %{status: :done, runs_count: 1} = Repo.reload!(timer)
  end

  @tag spec: "ontic.agents.chief_rest"
  test "a live session ends, and no chat of it starts until it is back", %{chief: chief, pm: pm} do
    id = start!(chief)
    writer = ToolsHelpers.session!(pm)
    {:ok, rested} = Rest.start(:owner, chief, "annex")
    await_status(id, :ended)

    assert {:error, {:refused, why}} = Runtime.start_session(chief, kind: :chat)
    assert why =~ "The one on annex is used instead."

    for to <- ["chief-of-staff", id] do
      message = %{"to" => to, "text" => "Is the release out?"}
      assert {:error, answer} = Tools.call(ToolsHelpers.ctx(writer), "messages.send", message)
      assert answer =~ "Write to annex/chief-of-staff."
    end

    {:ok, _back} = Agents.unarchive(:owner, rested)
    assert {:ok, _id} = Runtime.start_session(chief.id, kind: :chat)
  end

  @tag spec: "ontic.agents.chief_rest"
  test "a due promise and the owner's answer wait for it", %{chief: chief} do
    session = ToolsHelpers.session!(chief, %{status: :ended, end_reason: :idle})
    promise = promise!(session, DateTime.add(DateTime.utc_now(), -60))
    later = promise!(session, DateTime.add(DateTime.utc_now(), 86_400))
    {:ok, rested} = Rest.start(:owner, chief, "annex")
    watch = watch!(session, %{next_run_at: DateTime.utc_now(), label: "Set in the last turn"})
    {:ok, _job} = PromiseWake.schedule(promise)
    {:ok, _job} = PromiseWake.schedule(later)
    {:ok, _job} = Watches.schedule(watch, DateTime.utc_now())
    :ok = Notify.deliver_or_enqueue(session.id, "Yes, ship it.", "holds", "answer-1")

    # Each tries, starts nothing and waits.
    assert %{snoozed: 2, failure: 0} = drain!()
    assert Repo.reload!(promise).reminded_at == nil
    assert Repo.reload!(watch).runs_count == 0
    assert sessions(chief) == 1
    assert %{success: 0, snoozed: 0} = drain!()

    # All of them reach it at once, and what is not due yet keeps its time.
    {:ok, _back} = Agents.unarchive(:owner, rested)
    assert %{success: 3, snoozed: 0, failure: 0} = drain!()
    assert Repo.reload!(promise).reminded_at
    assert Repo.reload!(later).reminded_at == nil
    assert Repo.reload!(watch).runs_count == 1
    assert Repo.exists?(from r in Inbox.Row, where: r.message_id == "answer-1")
  end

  @tag spec: "ontic.agents.chief_rest"
  test "the card of its question says when it reads the answer", %{chief: chief, pm: pm} do
    ask_hold!(ToolsHelpers.session!(chief), 9001)
    ask_hold!(ToolsHelpers.session!(pm), 9002)

    resting = fn ->
      for %{data: %{hold: h}} <- Attention.state(cards: [], fleet: false).rows,
          h.resting,
          do: h.ref
    end

    assert resting.() == []

    {:ok, rested} = Rest.start(:owner, chief, "annex")
    assert resting.() == ["h-9001"]

    # A linked machine draws the same line.
    waiting = OnticWeb.Peer.ReadController.build_snapshot()["waiting"]
    linked!("annex", %{snapshot: %{"waiting" => waiting |> Jason.encode!() |> Jason.decode!()}})
    assert ["h-9001"] = for(%{data: %{hold: h}} <- Remote.rows(), h.resting, do: h.ref)

    {:ok, _back} = Agents.unarchive(:owner, rested)
    assert resting.() == []
  end

  @tag spec: "ontic.agents.chief_rest"
  test "only the owner's tap does it, and only with a chief on the other side", %{
    chief: chief,
    pm: pm
  } do
    linked!("bare", %{snapshot: %{"capabilities" => %{}}})
    linked!("attic", %{status: :offline})

    # One that is out of reach still counts by what it said last.
    assert %{name: "attic", online?: false} in Rest.machines()
    refute "bare" in Enum.map(Rest.machines(), & &1.name)

    session = ToolsHelpers.session!(chief)
    assert {:error, _why} = Rest.start({:agent, chief.id, session.id, 1}, chief, "annex")
    assert {:error, _why} = Rest.start(:owner, chief, "bare")
    assert {:error, _why} = Rest.start(:owner, pm, "annex")
    assert Repo.reload!(chief).archived_at == nil

    assert {:ok, rested} = Rest.start(:owner, chief, "attic")
    assert {:error, _why} = Rest.start(:owner, rested, "annex")
  end
end
