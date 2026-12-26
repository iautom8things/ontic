defmodule Ontic.Host.CommandEngineHostTest do
  # A command routine from Run now to its saved end, with the real runner, its files
  # and the database. The runner alone is in command_runner_host_test.exs.
  use Ontic.DataCase, async: true

  alias Ontic.{CommandRoutines, CommandWorld}
  alias Ontic.CommandRoutines.{Exec, Reconcile, Run}

  @moduletag :host
  @moduletag timeout: 60_000

  setup do
    Ontic.TestEnv.put(:start_background, true)
    runner = [tick: 1, grace: 3, last: 1]
    Ontic.TestEnv.put(Ontic.CommandRoutines, exec: Exec, runner: runner)
  end

  defp start!(script) do
    attrs = %{"name" => "Steps", "script" => script, "folder" => "/", "domain" => "work"}
    {:ok, routine} = CommandRoutines.create(attrs)
    {:ok, run} = CommandRoutines.run_now(routine, :owner)

    on_exit(fn ->
      with %{file: {:running, pid}} <- Exec.look(run), do: Exec.ask_stop(pid)
    end)

    # Before the sandbox goes, and before the last look above.
    on_exit(fn -> CommandWorld.stop(run.id) end)
    run
  end

  defp await(run, state, tries \\ 300) do
    now = Repo.reload!(run)

    cond do
      Run.state(now) == state -> now
      tries == 0 -> flunk("the run is #{Run.state(now)}, not #{state}: #{now.reason}")
      true -> receive(after: (100 -> await(run, state, tries - 1)))
    end
  end

  @tag spec: "ontic.command_routines.req.survives"
  @tag spec: "ontic.command_routines.req.boot"
  test "a run goes on without its Keeper, and boot follows the same pid to its saved end" do
    run =
      start!("""
      for n in 1 2 3 4; do echo "step $n"; sleep 1; done
      echo "Four steps done" > "$ONTIC_RESULT"
      """)

    %{pid: pid} = await(run, :running)
    CommandWorld.stop(run.id)
    assert Reconcile.boot(before: DateTime.utc_now()) == :ok

    ended = await(run, :ok)
    assert %{pid: ^pid, restarts: 1, exit_code: 0, attempt: 1, last_line: "step 4"} = ended
    assert String.trim(ended.result) == "Four steps done"
    assert ended.environment == ""
  end

  @tag spec: "ontic.command_routines.req.stop"
  test "a stop goes through the runner, and wins over an exit code of 0" do
    run = start!("trap 'exit 0' TERM; echo ready; while :; do sleep 0.1; done")
    await(run, :running)
    assert {:ok, asked} = CommandRoutines.stop(run.id, :owner)
    assert Run.state(asked) == :stopping
    assert %{reason: "Stopped by the owner.", exit_code: nil} = await(run, :stopped)
  end

  @tag spec: "ontic.command_routines.req.ends"
  test "a folder that is not there ends the run with that reason" do
    attrs = %{"name" => "Lost", "script" => "true", "folder" => "/nowhere", "domain" => "work"}
    {:ok, routine} = CommandRoutines.create(attrs)
    {:ok, run} = CommandRoutines.run_now(routine, :owner)
    on_exit(fn -> CommandWorld.stop(run.id) end)
    assert %{reason: "The folder /nowhere does not exist."} = await(run, :failed, 400)
  end
end
