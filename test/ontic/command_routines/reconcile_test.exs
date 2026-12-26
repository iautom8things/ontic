defmodule Ontic.CommandRoutines.ReconcileTest do
  # Boot and the sweep put runs, jobs and messages back on their feet, a stage
  # touches nothing, and one part that fails keeps no other from its repair.
  use Ontic.DataCase, async: true

  @moduletag :runtime

  import ExUnit.CaptureLog

  alias Ontic.{CommandRoutines, CommandWorld}
  alias Ontic.CommandRoutines.{Exec, Reconcile, Routine, Run, Runs}
  alias Ontic.Jobs.{CommandTell, CommandTick}

  @day 86_400

  setup do
    {:ok, now: DateTime.utc_now(), world: CommandWorld.start!()}
  end

  defp routine!(fields \\ []) do
    %Routine{name: "Nightly tests", script: "make test", domain: :work}
    |> struct!(fields)
    |> Repo.insert!()
  end

  defp run!(routine, fields \\ %{}) do
    {:ok, run} = Runs.begin(routine, Map.merge(%{trigger: "manual"}, fields))
    on_exit(fn -> CommandWorld.stop(run.id) end)
    run
  end

  defp jobs(worker) do
    Repo.all(from j in Oban.Job, where: j.worker == ^inspect(worker), order_by: j.id)
  end

  defp executing!(job, at) do
    job
    |> Oban.insert!()
    |> change(state: "executing", attempt: 3, attempted_at: at)
    |> Repo.update!()
  end

  @tag spec: "ontic.command_routines.req.boot"
  test "boot deletes what was deleted over a day ago, unless a run of it is open", %{now: now} do
    test = self()
    stub = Ontic.Env.get(Exec.Stub)
    remove = fn id -> send(test, {:removed, id}) && :ok end
    Ontic.TestEnv.put(Exec.Stub, Keyword.put(stub, :remove, remove))

    old = DateTime.add(now, -@day - 1)
    [gone, busy] = for _nth <- 1..2, do: routine!(deleted_at: old)
    recent = routine!(deleted_at: DateTime.add(now, -@day + 60))
    %{id: id} = run!(gone, %{finished_at: old, outcome: "ok"})
    run!(busy)

    assert Reconcile.boot(now: now, before: now) == :ok
    assert CommandRoutines.get(gone.id) == nil and CommandRoutines.get_run(id) == nil
    assert_received {:removed, ^id}
    assert CommandRoutines.get(busy.id) != nil and CommandRoutines.get(recent.id) != nil
  end

  @tag spec: "ontic.command_routines.req.boot"
  test "boot gives an interrupted job its attempt back and leaves a new one alone", %{now: now} do
    slot = DateTime.add(now, 60)
    before = DateTime.add(now, -10)
    [tick, tell] = [CommandTick.job(Ecto.UUID.generate(), slot), CommandTell.job("r", "m")]
    cut = for job <- [tick, tell], do: executing!(job, DateTime.add(before, -5))
    running = executing!(CommandTick.job(Ecto.UUID.generate(), slot), now)

    Reconcile.boot(now: now, before: before)
    for job <- cut, do: assert(%{state: "available", attempt: 2} = Repo.reload!(job))
    assert %{state: "executing", attempt: 3} = Repo.reload!(running)
  end

  @tag spec: "ontic.command_routines.req.boot"
  test "every open run gets a Keeper, at boot and when one crashed", %{now: now, world: world} do
    run = run!(routine!())
    {:ok, run} = Runs.claim(run, "a")
    Exec.Stub.launch(run, [])
    CommandWorld.take(world, run, 4711)
    ended = run!(routine!(), %{finished_at: now, outcome: "ok"})

    Reconcile.boot(now: now, before: now)
    CommandWorld.settled(run.id)
    assert %{pid: 4711, restarts: 1} = Repo.reload!(run)
    assert CommandWorld.keeper(ended.id) == nil

    # A Keeper that comes back in a running Ontic counts no restart.
    CommandWorld.stop(run.id)
    Reconcile.sweep(now)
    assert CommandWorld.keeper(run.id) != nil
    CommandWorld.settled(run.id)
    assert %{restarts: 1} = Repo.reload!(run)
  end

  @tag spec: "ontic.command_routines.req.boot"
  @tag spec: "ontic.command_routines.req.saved_first"
  test "a message with no job is sent again under its last id, and given up after a day",
       %{now: now} do
    told = fn finished_at ->
      run!(routine!(), %{finished_at: finished_at, outcome: "ok", tell: "pending"})
    end

    recent = told.(now)
    again = told.(DateTime.add(now, -3600))
    waiting = told.(now)
    old = told.(DateTime.add(now, -@day))

    again.id
    |> CommandTell.job("cmd-#{again.id}-1")
    |> Oban.insert!()
    |> change(state: "discarded")
    |> Repo.update!()

    Oban.insert!(CommandTell.job(waiting.id, Run.message_id(waiting)))

    Reconcile.sweep(now)
    Reconcile.sweep(now)

    live = for %{state: "available"} = job <- jobs(CommandTell), do: job.args["message_id"]

    assert Enum.sort(live) ==
             Enum.sort([Run.message_id(recent), "cmd-#{again.id}-1", Run.message_id(waiting)])

    assert %{tell: "failed", tell_error: "It was still not sent after 24 hours."} =
             Repo.reload!(old)
  end

  @tag spec: "ontic.command_routines.req.boot"
  test "a slot missed by two hours or less runs once, an older one leaves one missed run",
       %{now: now} do
    Ontic.TestEnv.put(Ontic.Watches, ready: true)
    daily = "47 4 * * *"
    recent = routine!(cron: daily, next_run_at: DateTime.add(now, -7_100))
    old = routine!(cron: daily, next_run_at: DateTime.add(now, -5 * 3600))
    ahead = routine!(cron: daily, next_run_at: DateTime.add(now, 3600))
    fresh = routine!(cron: daily)

    for fields <- [[cron: nil], [cron: daily, enabled: false], [cron: daily, deleted_at: now]],
        do: routine!(fields)

    Reconcile.boot(now: now, before: now)
    ticks = Map.new(jobs(CommandTick), &{&1.args["routine_id"], &1})

    assert ticks |> Map.keys() |> Enum.sort() ==
             Enum.sort(for r <- [recent, old, ahead, fresh], do: r.id)

    assert ticks[ahead.id].scheduled_at == ahead.next_run_at
    assert DateTime.after?(Repo.reload!(fresh).next_run_at, now)

    for routine <- [recent, old], do: assert(CommandTick.perform(ticks[routine.id]) == :ok)
    assert [%{trigger: "scheduled", outcome: nil} = run] = CommandRoutines.runs(recent.id)
    on_exit(fn -> CommandWorld.stop(run.id) end)
    assert [%{outcome: "missed"}] = CommandRoutines.runs(old.id)

    # Each waits for its next slot now, so another sweep adds nothing.
    count = length(jobs(CommandTick))
    Reconcile.sweep(now)
    assert length(jobs(CommandTick)) == count
  end

  @tag spec: "ontic.command_routines.req.boot"
  test "a stage, a lane and a quiet boot touch nothing", %{now: now} do
    run = run!(routine!(cron: "47 4 * * *"))
    pending = run!(routine!(), %{finished_at: now, outcome: "ok", tell: "pending"})
    deleted = routine!(deleted_at: DateTime.add(now, -3 * @day))

    for mode <- [:stage, :quiet, false] do
      Ontic.TestEnv.put(:start_background, mode)
      assert Reconcile.boot(now: now, before: now) == :ok
      assert Reconcile.sweep(now) == :ok
    end

    assert jobs(CommandTick) == [] and jobs(CommandTell) == []
    assert CommandWorld.keeper(run.id) == nil
    assert Repo.reload!(pending) == pending and Repo.reload!(deleted) == deleted
  end

  @tag spec: "ontic.command_routines.req.boot"
  test "what can't be repaired is logged and stops neither the others nor the sweep around it",
       %{now: now} do
    broken = routine!(cron: "no cron at all", script: "secret script")
    good = routine!(cron: "47 4 * * *")
    Ontic.TestEnv.put(Ontic.Watches, ready: true)

    log = capture_log(fn -> assert %{flows: _} = Ontic.Jobs.ReliabilitySweep.run(now) end)
    assert log =~ "command routines, slots not repaired"
    refute log =~ "secret script"
    assert Repo.reload!(broken).next_run_at == nil
    assert Repo.reload!(good).next_run_at != nil
  end
end
