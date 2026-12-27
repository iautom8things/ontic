defmodule Ontic.Runtime.RestartTest do
  # async: false -- it starts and kills a second Ontic, which takes the machine's cores and ports
  #
  # A real Ontic with five agents in the middle of a turn is killed and started again,
  # as an update does. test/restart/machine.exs is that Ontic. It keeps its data in SQLite,
  # so the test runs on that build only.
  use ExUnit.Case, async: false

  @moduletag :runtime
  @moduletag timeout: 180_000

  if Ontic.Repo.__adapter__() != Ecto.Adapters.SQLite3,
    do: @moduletag(skip: "the throwaway Ontic needs the SQLite build")

  @tag spec: "ontic.runtime.session.req.recovery"
  test "five agents in a turn go on in their own sessions, also when their login was marked anew" do
    dir = Ontic.TestTmp.dir!("restart")
    work(dir, mark: true)

    status = again(dir)
    assert %{"worked" => 5, "going" => 5, "stopped" => 0} = status
    assert length(status["sessions"]) == 5
    assert Enum.all?(status["sessions"], &(&1["status"] != "ended"))
  end

  @tag spec: "ontic.runtime.session.req.recovery"
  @tag spec: "ontic.runtime.session.req.recovery_report"
  test "agents whose sessions cannot be resumed go on in new sessions of the same threads" do
    dir = Ontic.TestTmp.dir!("restart")
    work(dir, mark: true)

    status = again(dir, env: [{"RESTART_RESUMABLE", "false"}])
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
  test "an agent killed with helpers, two workers, a timer and a flow open hears of each once" do
    dir = Ontic.TestTmp.dir!("restart")
    work(dir, stage: "orders")
    status = again(dir, stage: "collect")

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

  defp work(dir, opts) do
    port = machine(dir, opts[:stage] || "work", [])
    read(port, "WORKING")

    if opts[:mark] do
      Port.command(port, "mark\n")
      read(port, "MARKED")
    end

    {:os_pid, pid} = Port.info(port, :os_pid)
    {_, 0} = System.cmd("kill", ["-9", to_string(pid)])
    assert_receive {^port, {:exit_status, _}}, 10_000
  end

  defp again(dir, opts \\ []) do
    port = machine(dir, opts[:stage] || "again", opts[:env] || [])
    "STATUS " <> json = read(port, "STATUS ")
    Jason.decode!(json)
  end

  defp machine(dir, stage, env) do
    script = Path.expand("test/restart/machine.exs")
    [web, agent] = for _ <- 1..2, do: to_string(free_port())

    # The VM itself, with this run's compiled code, so the signal reaches Ontic.
    args =
      Enum.flat_map(:code.get_path(), &["-pa", to_string(&1)]) ++
        ["-noshell", "-s", "elixir", "start_cli", "-extra"] ++
        ["-S", "mix", "run", "--no-start", "--no-compile", script, dir, stage, web, agent]

    env = for {k, v} <- [{"MIX_ENV", "test"} | env], do: {to_charlist(k), to_charlist(v)}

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

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end
end
