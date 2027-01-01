defmodule Ontic.Runtime.RestartTest do
  # async: false -- it starts and kills a second Ontic, which takes the machine's cores and ports
  #
  # A real Ontic with five agents in the middle of a turn is killed and started again,
  # as an update does. test/restart/machine.exs is that Ontic. It keeps its data in SQLite,
  # so the test runs on that build only.
  #
  # The Ontics of all tests run before the first one, four at a time. Each has a folder and
  # ports of its own, and most of their time is waiting. A test then reads what its own one said.
  use ExUnit.Case, async: false

  @moduletag :runtime
  @moduletag timeout: 180_000

  if Ontic.Repo.__adapter__() != Ecto.Adapters.SQLite3,
    do: @moduletag(skip: "the throwaway Ontic needs the SQLite build")

  @new_sessions [{"RESTART_RESUMABLE", "false"}]
  @handed @new_sessions ++ [{"RESTART_HANDED", "true"}]

  # What each one does until it is killed, and as what it starts again.
  @runs %{
    same: {[mark: true], []},
    new: {[mark: true], [env: @new_sessions]},
    orders: {[stage: "orders"], [stage: "collect"]},
    swarm: {[stage: "swarm"], [stage: "swarm_again"]},
    swarm_new: {[stage: "swarm", env: @new_sessions], [stage: "swarm_again", env: @new_sessions]},
    swarm_handed: {[stage: "swarm", env: @handed], [stage: "swarm_again", env: @handed]},
    events: {[stage: "events"], [stage: "events_again"]},
    events_handed: {[stage: "events", env: @handed], [stage: "events_again", env: @handed]}
  }

  setup_all do
    said =
      @runs
      |> Task.async_stream(fn {name, run} -> {name, killed_and_again(run)} end,
        max_concurrency: 4,
        ordered: false,
        timeout: 600_000
      )
      |> Map.new(fn {:ok, said} -> said end)

    {:ok, said: said}
  end

  defp killed_and_again({before, later}) do
    dir = Ontic.TestTmp.dir!("restart")
    work(dir, before)
    {:ok, again(dir, later)}
  rescue
    # Only the test of this one fails.
    error -> {:error, error, __STACKTRACE__}
  end

  defp status!(said, name) do
    case Map.fetch!(said, name) do
      {:ok, status} -> status
      {:error, error, stacktrace} -> reraise error, stacktrace
    end
  end

  @tag spec: "ontic.runtime.session.req.recovery"
  test "five agents in a turn go on in their own sessions, also when their login was marked anew",
       %{said: said} do
    status = status!(said, :same)
    assert %{"worked" => 5, "going" => 5, "stopped" => 0} = status
    assert length(status["sessions"]) == 5
    assert Enum.all?(status["sessions"], &(&1["status"] != "ended"))
  end

  @tag spec: "ontic.runtime.session.req.recovery"
  @tag spec: "ontic.runtime.session.req.recovery_report"
  test "agents whose sessions cannot be resumed go on in new sessions of the same threads", %{
    said: said
  } do
    status = status!(said, :new)
    assert %{"worked" => 5, "going" => 5, "stopped" => 0} = status

    threads = Enum.group_by(status["sessions"], & &1["thread"])
    assert map_size(threads) == 5

    for {_thread, [old, new]} <- threads do
      assert %{"status" => "ended", "end_reason" => "host_restarted"} = old
      assert new["status"] != "ended"
    end
  end

  @tag spec: "ontic.runtime.session.req.recovery"
  @tag spec: "ontic.workers.req.oban_flows"
  @tag spec: "ontic.helpers.answer_returns"
  @tag spec: "ontic.runtime.session.req.turns_at_once"
  test "an agent killed with helpers, two workers, a timer and a flow open hears of each once", %{
    said: said
  } do
    status = status!(said, :orders)

    assert Enum.frequencies_by(status["messages"], & &1["via"]) == %{
             # One was in its turn, the other had not begun and waited in line.
             "helpers.answer" => 2,
             "workers.notify" => 2,
             "watches" => 1,
             "flows" => 1
           }

    assert status["flows"] == ["completed"]

    # The queued worker started after the first one gave its place back.
    assert [
             %{"title" => "Dig", "status" => "started", "sessions" => 1},
             %{"title" => "Plant", "status" => "started", "sessions" => 1}
           ] = status["workers"]

    assert status["notes"] == 0
  end

  for {name, run} <- [
        {"in the same sessions", :swarm},
        {"in new sessions", :swarm_new},
        {"in new sessions, with a wake that had just gone out", :swarm_handed}
      ] do
    @run run
    @tag spec: "ontic.swarms.wakes"
    @tag spec: "ontic.swarms.rounds"
    test "a swarm killed in the middle goes on #{name}: each wake comes once and the rounds count on",
         %{said: said} do
      status = status!(said, @run)

      assert [
               %{"to" => "ada", "depth" => 1, "state" => "woken", "got" => 1},
               %{"to" => "bob", "depth" => 2, "state" => "woken", "got" => 1},
               %{"to" => "ada", "text" => "!reply Third.", "state" => "woken", "got" => 1},
               %{"to" => "ada", "text" => "!reply Fourth.", "depth" => 3, "got" => 1}
             ] = status["mentions"]

      assert status["settled"]
    end
  end

  for {name, run} <- [
        {"on its way", :events},
        {"just read, in a new session after it", :events_handed}
      ] do
    @run run
    @tag spec: "ontic.events.wake"
    test "an event wakes its agent once when Ontic is killed with the message #{name}", %{
      said: said
    } do
      assert %{
               "settled" => true,
               "deliveries" => ["woken"],
               "matches" => 1,
               "noted" => true,
               "read" => 1
             } = status!(said, @run)
    end
  end

  defp work(dir, opts) do
    port = machine(dir, opts[:stage] || "work", opts[:env] || [])
    read(port, "WORKING")

    if opts[:mark] do
      Port.command(port, "mark\n")
      read(port, "MARKED")
    end

    {:os_pid, pid} = Port.info(port, :os_pid)
    {_, 0} = System.cmd("kill", ["-9", to_string(pid)])
    assert_receive {^port, {:exit_status, _}}, 10_000
  end

  defp again(dir, opts) do
    port = machine(dir, opts[:stage] || "again", opts[:env] || [])
    "STATUS " <> json = read(port, "STATUS ")
    Jason.decode!(json)
  end

  defp machine(dir, stage, env) do
    script = Path.expand("test/restart/machine.exs")

    # The VM itself, with this run's compiled code, so the signal reaches Ontic.
    args =
      Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)]) ++
        ["-noshell", "-s", "elixir", "start_cli", "-extra"] ++
        ["-S", "mix", "run", "--no-start", "--no-compile", script, dir, stage]

    # It builds nothing, so it takes no build lock. Before Elixir 1.21 a program that gets
    # the port of an older lock file waits for itself, and never starts.
    # Its temporary files go with the folder of the test.
    env = [{"MIX_ENV", "test"}, {"MIX_OS_CONCURRENCY_LOCK", "0"}, {"TMPDIR", dir} | env]
    env = for {k, v} <- env, do: {to_charlist(k), to_charlist(v)}

    Port.open(
      {:spawn_executable, System.find_executable("erl")},
      [:binary, :exit_status, line: 65_536, args: args, env: env]
    )
  end

  defp read(port, start) do
    receive do
      {^port, {:data, {_eol, line}}} ->
        if String.starts_with?(line, start), do: line, else: read(port, start)

      {^port, {:exit_status, status}} ->
        flunk("Ontic exited with #{status} before it said #{start}")
    after
      90_000 -> flunk("Ontic never said #{start}")
    end
  end
end
