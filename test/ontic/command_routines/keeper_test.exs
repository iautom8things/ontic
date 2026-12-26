defmodule Ontic.CommandRoutines.KeeperTest do
  # One Keeper follows one run through the database, on a runner and files in memory.
  use Ontic.DataCase, async: true

  @moduletag :runtime

  import ExUnit.CaptureLog

  alias Ontic.{CommandRoutines, CommandWorld}
  alias Ontic.CommandRoutines.{Exec, Keeper, Run, Runs}

  setup do
    {:ok, routine} =
      CommandRoutines.create(%{
        "name" => "Nightly tests",
        "script" => "make test",
        "environment" => "CI=1",
        "domain" => "work"
      })

    {:ok, routine: routine, world: CommandWorld.start!()}
  end

  # The run's row alone: a test starts the Keeper itself, on the world's clock.
  defp run!(routine, fields \\ %{trigger: "manual"}) do
    {:ok, run} = Runs.begin(routine, fields)
    run
  end

  defp stub(changes) do
    stub = Ontic.Env.get(Exec.Stub, [])
    Ontic.TestEnv.put(Exec.Stub, Keyword.merge(stub, changes))
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a run is launched, followed and ended, with its boot saved before the launch",
       %{routine: routine, world: world} do
    run = run!(routine)
    test = self()
    %{launch: launch} = Map.new(Ontic.Env.get(Exec.Stub))

    stub(
      launch: fn run, env ->
        send(test, {:row, Repo.reload!(run)})
        launch.(run, env)
      end
    )

    CommandWorld.keep!(world, run)
    assert_received {:row, %{boot_id: "a", pid: nil, started_at: %DateTime{}}}

    assert [{%Run{script: "make test"}, env}] = CommandWorld.launches(world)
    env = Map.new(env)
    assert %{"CI" => "1", "ONTIC_TRIGGER" => "manual", "ONTIC_ATTEMPT" => "1"} = env
    assert env["ONTIC_RESULT"] == Path.join(Exec.dir(run.id, 1), "result.md")

    # Nothing took it yet, and ten seconds are not over.
    assert CommandWorld.look(run.id) == :ok
    CommandWorld.take(world, run, 4711)
    assert CommandWorld.look(run.id) == :ok
    assert %{pid: 4711, group_id: 4710, restarts: 0} = following = Repo.reload!(run)
    assert Run.state(following) == :running

    CommandWorld.finish(world, run, :exit, 0)
    assert CommandWorld.look(run.id) == :gone
    assert %{outcome: "ok", exit_code: 0, reason: nil} = Repo.reload!(run)
    assert length(CommandWorld.launches(world)) == 1
  end

  @tag spec: "ontic.command_routines.req.ends"
  @tag spec: "ontic.command_routines.req.boot"
  test "when Ontic stops after any step, the next one goes on: one start and one end",
       %{routine: routine, world: world} do
    run = run!(routine)

    # Every look is the last one of its Keeper.
    look = fn ->
      CommandWorld.keep!(world, run, boot?: true)
      CommandWorld.stop(run.id)
    end

    look.()
    look.()
    assert %{boot_id: "a", pid: nil, restarts: 0} = Repo.reload!(run)
    # The second Keeper knew nothing of the first launch. Two runners race for one file.
    assert length(CommandWorld.launches(world)) == 2
    CommandWorld.take(world, run, 4711)
    CommandWorld.take(world, run, 4712)

    look.()
    assert %{pid: 4711, restarts: 1} = Repo.reload!(run)
    look.()
    assert %{pid: 4711, restarts: 2} = Repo.reload!(run)

    CommandWorld.finish(world, run, :exit, 3)
    look.()
    ended = Repo.reload!(run)
    assert %{outcome: "failed", exit_code: 3, reason: "Exit code 3."} = ended
    look.()
    assert Repo.reload!(run) == ended
    assert length(CommandWorld.launches(world)) == 2
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a stop reaches the runner every 5 seconds and kills its group after a minute",
       %{routine: routine, world: world} do
    run = run!(routine)
    CommandWorld.keep!(world, run)
    CommandWorld.take(world, run, 4711)
    CommandWorld.look(run.id)

    # The Keeper reads its row again when it is told, not only every 30 seconds.
    assert {:ok, _run} = CommandRoutines.stop(run.id, :owner)
    CommandWorld.settled(run.id)
    CommandWorld.look(run.id)
    assert CommandWorld.signals(world) == [{:ask_stop, 4711}]

    CommandWorld.pass(world, 5_000)
    CommandWorld.look(run.id)
    assert CommandWorld.signals(world) == [{:ask_stop, 4711}, {:ask_stop, 4711}]

    CommandWorld.pass(world, 55_000)
    CommandWorld.look(run.id)
    assert List.last(CommandWorld.signals(world)) == {:kill, 4710}

    CommandWorld.vanish(world)
    for _look <- 1..3, do: {CommandWorld.look(run.id), CommandWorld.pass(world, 5_000)}
    assert %{outcome: "stopped", reason: "Stopped by the owner."} = Repo.reload!(run)
  end

  @tag spec: "ontic.command_routines.req.stop"
  test "a group the system did not name at first is asked for again and saved, so a stop can end it",
       %{routine: routine, world: world} do
    %{group: group} = Map.new(Ontic.Env.get(Exec.Stub))
    stub(group: fn _pid -> nil end)
    run = run!(routine)
    CommandWorld.keep!(world, run)
    CommandWorld.take(world, run, 4711)
    for _look <- 1..2, do: CommandWorld.look(run.id)
    assert %{pid: 4711, group_id: nil} = Repo.reload!(run)

    stub(group: group)
    CommandWorld.look(run.id)
    assert %{pid: 4711, group_id: 4710} = Repo.reload!(run)

    # The runner vanishes under another Keeper, which can ask for nothing any more.
    CommandWorld.stop(run.id)
    CommandWorld.vanish(world)
    CommandWorld.keep!(world, run)
    for _look <- 1..3, do: {CommandWorld.look(run.id), CommandWorld.pass(world, 5_000)}
    assert CommandWorld.signals(world) == [{:kill, 4710}]
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a runner that vanished ends the run after 3 looks, and only this boot's group is killed",
       %{routine: routine, world: world} do
    lose = fn vanish ->
      run = run!(routine)
      CommandWorld.keep!(world, run)
      CommandWorld.take(world, run, 4711)
      CommandWorld.look(run.id)
      vanish.(run)
      for _look <- 1..2, do: {CommandWorld.look(run.id), CommandWorld.pass(world, 5_000)}
      assert Repo.reload!(run).finished_at == nil
      # The Keeper's own timer looks too, but only the clock moves the count.
      CommandWorld.look(run.id)
      Repo.reload!(run)
    end

    assert %{outcome: "failed", reason: reason} = lose.(fn _run -> CommandWorld.vanish(world) end)
    assert reason == "It disappeared without an exit code."
    assert CommandWorld.signals(world) == [{:kill, 4710}]

    # Ontic starts with the machine, so another Keeper finds the run.
    rebooted =
      lose.(fn run ->
        CommandWorld.stop(run.id)
        CommandWorld.reboot(world, "b")
        CommandWorld.keep!(world, run, boot?: true)
      end)

    assert %{outcome: "interrupted", restarts: 0} = rebooted
    assert CommandWorld.signals(world) == [{:kill, 4710}]
  end

  @tag spec: "ontic.command_routines.req.retry"
  test "one Keeper goes on with the next try", %{routine: routine, world: world} do
    {:ok, routine} = CommandRoutines.update(routine, %{"retries" => "1", "retry_minutes" => "1"})
    run = run!(routine)
    CommandWorld.keep!(world, run)
    CommandWorld.take(world, run, 4711)
    CommandWorld.look(run.id)
    CommandWorld.finish(world, run, :exit, 1)
    assert CommandWorld.look(run.id) == :ok

    waiting = Repo.reload!(run)
    assert Run.state(waiting) == :waiting
    CommandWorld.look(run.id)
    assert [_first] = CommandWorld.launches(world)

    # The minute is over.
    waiting |> change(retry_at: DateTime.add(DateTime.utc_now(), -1)) |> Repo.update!()
    Keeper.poke(run.id)
    CommandWorld.settled(run.id)
    assert [_first, {%{attempt: 2} = second, env}] = CommandWorld.launches(world)
    assert {"ONTIC_ATTEMPT", "2"} in env

    CommandWorld.take(world, second, 4712)
    CommandWorld.look(run.id)
    assert %{pid: 4712, retry_at: nil} = Repo.reload!(run)
    CommandWorld.finish(world, second, :exit, 0)
    assert CommandWorld.look(run.id) == :gone
    assert %{outcome: "ok", attempt: 2} = Repo.reload!(run)
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a launch that keeps failing ends the run with its reason, or with one of Ontic's",
       %{routine: routine, world: world} do
    for {launch, reason} <- [
          {fn _run, _env -> {:error, "The folder ~/x does not exist."} end,
           "The folder ~/x does not exist."},
          {fn _run, _env -> raise "make test" end, "It did not start."}
        ] do
      stub(launch: launch)
      run = run!(routine)

      log =
        capture_log(fn ->
          CommandWorld.keep!(world, run)
          for _try <- 1..3, do: {CommandWorld.pass(world, 10_000), CommandWorld.look(run.id)}
        end)

      assert %{outcome: "failed", reason: ^reason} = Repo.reload!(run)
      refute log =~ "make test"
    end
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a slot that waited too long is not started", %{routine: routine, world: world} do
    slot = DateTime.add(DateTime.utc_now(), -7_300)
    run = run!(routine, %{trigger: "scheduled", scheduled_for: slot})
    CommandWorld.keep!(world, run)
    assert %{outcome: "missed", started_at: nil} = Repo.reload!(run)
    assert CommandWorld.launches(world) == []
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a run that starts during an update waits for the next Ontic",
       %{routine: routine, world: world} do
    state = Ontic.TestTmp.dir!("command-drain")
    Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, state))
    drain = Path.join(state, "update-drain-deploy-1")
    File.write!(drain, "")

    run = run!(routine)
    CommandWorld.keep!(world, run)
    assert CommandWorld.look(run.id) == :ok
    assert CommandWorld.launches(world) == []

    File.rm!(drain)
    CommandWorld.look(run.id)
    assert [_launch] = CommandWorld.launches(world)
  end

  @tag spec: "ontic.command_routines.req.boot"
  test "looks that fail leave the run to the sweep, and no log shows the script",
       %{routine: routine, world: world} do
    run = run!(routine)
    stub(look: fn _run -> raise "make test" end)

    log =
      capture_log(fn ->
        CommandWorld.keep!(world, run)
        for _look <- 1..9, do: CommandWorld.look(run.id)
      end)

    assert CommandWorld.keeper(run.id) == nil
    assert Repo.reload!(run).finished_at == nil
    assert log =~ "a look failed, RuntimeError"
    refute log =~ "make test"
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a crash report leaves the script out", %{routine: routine, world: world} do
    run = run!(routine)
    CommandWorld.keep!(world, run)
    status = run.id |> CommandWorld.keeper() |> :sys.get_status()
    refute inspect(status, limit: :infinity, printable_limit: :infinity) =~ "make test"
  end

  @tag spec: "ontic.command_routines.req.one_run"
  test "a run has one Keeper, and Run now starts it only where commands run",
       %{routine: routine, world: world} do
    Ontic.TestEnv.put(:start_background, false)
    {:ok, run} = CommandRoutines.run_now(routine, :owner)
    assert CommandWorld.keeper(run.id) == nil

    Ontic.TestEnv.put(:start_background, true)
    on_exit(fn -> CommandWorld.stop(run.id) end)
    assert Keeper.ensure(run) == :ok
    keeper = CommandWorld.keeper(run.id)
    assert Keeper.ensure(run) == :ok
    assert CommandWorld.keeper(run.id) == keeper
    CommandWorld.settled(run.id)
    assert [_launch] = CommandWorld.launches(world)
    assert Keeper.poke(Ecto.UUID.generate()) == :ok
  end

  @tag spec: "ontic.command_routines.req.ends"
  @tag spec: "ontic.command_routines.req.saved_first"
  test "the log is announced while it grows, and what the run said is saved with one message",
       %{routine: routine, world: world} do
    agent = Ontic.Agents.get("triage-pm")
    {:ok, routine} = CommandRoutines.update(routine, %{"agent_id" => agent.id})
    %{id: id} = run = run!(routine)
    dir = Exec.dir(id, 1)
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(Path.dirname(dir)) end)

    Phoenix.PubSub.subscribe(Ontic.PubSub, CommandRoutines.topic())
    CommandWorld.keep!(world, run)
    CommandWorld.take(world, run, 4711)
    CommandWorld.look(id)

    File.write!(Path.join(dir, "output.log"), "suite 1\nsuite 2\n")
    CommandWorld.look(id)
    assert_receive {:command_log, ^id, "suite 2"}
    # The same log again is no news.
    CommandWorld.pass(world, 2_000)
    CommandWorld.look(id)
    refute_received {:command_log, _id, _line}

    File.write!(Path.join(dir, "result.md"), "3 suites failed\n")
    CommandWorld.finish(world, run, :exit, 0)
    assert CommandWorld.look(id) == :gone

    ended = Repo.reload!(run)
    assert %{outcome: "ok", last_line: "suite 2", tell: "pending", tell_kind: "result"} = ended
    assert String.trim(ended.result) == "3 suites failed"
    assert Repo.reload!(routine).last_success_at == ended.started_at

    assert [%{args: args}] =
             Repo.all(from j in Oban.Job, where: j.worker == "Ontic.Jobs.CommandTell")

    assert args == %{"run_id" => id, "message_id" => Run.message_id(run)}
  end

  @tag spec: "ontic.command_routines.req.data"
  test "what a run said is screened, and without a verdict its file is named" do
    screened = &Keeper.screened(&1, &2, "/state/result.md")
    assert screened.("", nil) == %{result: nil, last_line: nil}
    assert screened.("3 failed", "bye") == %{result: "3 failed", last_line: "bye"}

    Ontic.ToolsHelpers.use_secrets(impl: Ontic.FoundSecrets)
    assert screened.("a ghp_b", "ghp_") == %{result: "a [redacted]b", last_line: "[redacted]"}

    Ontic.ToolsHelpers.unfinished_secrets()

    assert screened.("3 failed", "bye") == %{
             result: "Ontic could not check this text for secrets. It is in /state/result.md.",
             last_line: nil
           }
  end
end
