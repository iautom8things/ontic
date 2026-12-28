defmodule Ontic.Ops.CmdTest do
  use ExUnit.Case, async: true

  @moduletag :ops

  import Ontic.RuntimeCase, only: [eventually: 2]
  alias Ontic.Ops.Cmd

  @tag spec: "ontic.platform.bounded_commands"
  test "run_group returns exit status, separates stderr, handles stdin EOF, and reports stdin_closed" do
    assert Process.info(self(), :trap_exit) == {:trap_exit, false}

    assert Cmd.run_group("/bin/sh", ["-c", "printf finished; exit 23"], []) ==
             {:ok, {"finished", 23}}

    input = :binary.copy(<<0, 255, 10>>, 50_000)

    assert Cmd.run_group("/bin/sh", ["-c", "cat; printf diagnostic >&2"],
             input: input,
             separate_stderr?: true
           ) == {:ok, {{input, "diagnostic"}, 0}}

    assert Cmd.run_group("/bin/cat", [], input: "", timeout: 1_000) == {:ok, {"", 0}}

    # The command can end before or after its input was accepted.
    assert Cmd.run_group("/bin/false", [], input: :binary.copy("text", 2_000_000)) in [
             {:error, :stdin_closed},
             {:ok, {"", 1}}
           ]
  end

  @tag spec: "ontic.platform.bounded_commands"
  test "brutally killing the caller stops the group including its grandchild" do
    pids = Path.join(Ontic.TestTmp.dir!("cmd-group"), "pids")

    script = """
    printf '%s\n' "$$" >>"$1"
    /bin/sh -c 'trap "" TERM; printf "%s\n" "$$" >>"$1"; /bin/sleep 60 & printf "%s\n" "$!" >>"$1"; wait' child "$1"
    """

    supervisor = start_supervised!(Task.Supervisor)

    task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        Cmd.run_group("/bin/sh", ["-c", script, "parent", pids], [])
      end)

    assert eventually(fn -> length(read_pids(pids)) == 3 end, 3_000)
    os_pids = read_pids(pids)
    on_exit(fn -> Enum.each(os_pids, &kill/1) end)

    Task.shutdown(task, :brutal_kill)
    assert eventually(fn -> Enum.all?(os_pids, &gone?/1) end, 1_000)
  end

  @tag spec: "ontic.platform.bounded_commands"
  test "a hung leaf dies with its caller, a clean leaf skips kill, and max_bytes caps output" do
    pids = Path.join(Ontic.TestTmp.dir!("cmd-leaf"), "pids")
    script = ~s(printf '%s\n' "$$" >"$1"; exec /bin/sleep 60)

    caller =
      start_supervised!(
        {Task, fn -> Cmd.run_leaf("/bin/sh", ["-c", script, "leaf", pids], []) end}
      )

    ref = Process.monitor(caller)

    assert eventually(fn -> length(read_pids(pids)) == 1 end, 3_000)
    [leaf] = read_pids(pids)
    on_exit(fn -> kill(leaf) end)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^ref, :process, ^caller, :killed}
    assert eventually(fn -> gone?(leaf) end, 1_000)

    mfa = {Cmd, :stop_leaf, 2}
    :erlang.trace_pattern(mfa, true, [:local])
    :erlang.trace(self(), true, [:call, :set_on_spawn])
    on_exit(fn -> :erlang.trace_pattern(mfa, false, [:local]) end)

    assert Cmd.run_leaf("/bin/echo", ["finished"], []) == {:ok, {"finished\n", 0}}
    refute_received {:trace, _, :call, {Cmd, :stop_leaf, _}}

    assert Cmd.run_leaf("/usr/bin/yes", [], max_bytes: 1024) == {:error, :max_bytes}
  end

  @tag spec: "ontic.platform.bounded_commands"
  @tag :tmp_dir
  test "pre-exec setpgid EPERM retries once on run_group while run_guarded runs only once", %{
    tmp_dir: dir
  } do
    message = "Cannot set effective group to 0: Operation not permitted\n"
    guarded_script = ~S(printf x >> calls; printf '%s' "$1" >&2; exit 1)
    deadline = System.monotonic_time(:millisecond) + to_timeout(second: 5)

    assert {:ok, {^message, 1}} =
             Cmd.run_guarded("/bin/sh", ["-c", guarded_script, "test", message], deadline,
               cd: dir
             )

    assert File.read!(Path.join(dir, "calls")) == "x"

    marker = Path.join(dir, "tried")
    script = Path.join(dir, "flaky")

    File.write!(script, """
    #!/bin/sh
    if [ ! -e "#{marker}" ]; then
      : >"#{marker}"
      printf 'Cannot set effective group to 0: Operation not permitted\\n' >&2
      exit 1
    fi
    cat
    """)

    File.chmod!(script, 0o755)

    assert Cmd.run_group(script, [], input: "payload", separate_stderr?: true) ==
             {:ok, {{"payload", ""}, 0}}
  end

  @tag spec: "ontic.platform.bounded_commands"
  @tag :tmp_dir
  test "a guarded shell that fails before it is ready is tried once more, and only once", %{
    tmp_dir: dir
  } do
    shell = Path.join(dir, "shell")
    tries = Path.join(dir, "tries")

    # Fails as erlexec does while `failing` says so, else it is the real shell.
    File.write!(shell, """
    #!/bin/sh
    printf x >>"#{tries}"
    if [ "$(wc -c <"#{tries}")" -le "$FAILING" ]; then
      printf 'Cannot set effective group to 0: Operation not permitted\\n' >&2
      exit 1
    fi
    exec /bin/sh "$@"
    """)

    File.chmod!(shell, 0o755)

    run = fn failing ->
      File.rm(tries)
      deadline = System.monotonic_time(:millisecond) + to_timeout(second: 10)
      opts = [shell: shell, env: [{"FAILING", failing}]]
      {Cmd.run_guarded("/bin/echo", ["ran"], deadline, opts), File.read!(tries)}
    end

    assert run.("1") == {{:ok, {"ran\n", 0}}, "xx"}

    message = "Cannot set effective group to 0: Operation not permitted\n"
    assert run.("9") == {{:ok, {message, 1}}, "xx"}
  end

  # Traced, since erlexec forgets a kill too seldom to wait for it.
  @tag spec: "ontic.platform.stopped_commands_end"
  test "a stop returns at once and is asked again until the command is gone" do
    {:ok, pid, os_pid} =
      :exec.run(~c"trap '' TERM; echo ready; while :; do sleep 0.1; done", [
        {:group, 0},
        :kill_group,
        {:kill_timeout, 2},
        :monitor,
        :stdout
      ])

    on_exit(fn -> Cmd.kill_group(os_pid) end)
    assert_receive {:stdout, ^os_pid, "ready\n"}, 5_000

    stopper =
      Task.async(fn ->
        receive do: (:go -> Cmd.stop(os_pid))
        System.monotonic_time(:millisecond)
      end)

    :erlang.trace_pattern({:exec, :stop, 1}, true, [])
    on_exit(fn -> :erlang.trace_pattern({:exec, :stop, 1}, false, []) end)
    :erlang.trace(stopper.pid, true, [:call, :set_on_spawn, {:tracer, self()}])

    asked = System.monotonic_time(:millisecond)
    send(stopper.pid, :go)
    assert Task.await(stopper) - asked < 1_000

    assert_receive {:trace, _pid, :call, {:exec, :stop, [^os_pid]}}, 1_000
    assert_receive {:trace, _pid, :call, {:exec, :stop, [^os_pid]}}, 3_000
    assert_receive {:DOWN, ^os_pid, :process, ^pid, _reason}, 5_000
  end

  @tag spec: "ontic.platform.stopped_commands_end"
  test "a command that is already gone can be stopped" do
    {:ok, pid, os_pid} = :exec.run(~c"exit 0", [:monitor])
    assert_receive {:DOWN, ^os_pid, :process, ^pid, _reason}, 5_000
    assert Cmd.stop(os_pid) == :ok
  end

  @tag spec: "ontic.platform.stopped_commands_end"
  test "only Cmd and LastChildren ask erlexec for a stop" do
    asking = for file <- Path.wildcard("lib/**/*.ex"), File.read!(file) =~ ":exec.stop", do: file
    assert Enum.sort(asking) == ["lib/ontic/ops/cmd.ex", "lib/ontic/ops/last_children.ex"]
  end

  test "a process group is only ever killed through kill_group, which Linux's kill reads right" do
    direct =
      for file <- Path.wildcard("lib/**/*.ex"),
          file != "lib/ontic/ops/cmd.ex",
          File.read!(file) =~ ~r/"-KILL", "-/,
          do: file

    assert direct == []
    assert {_, status} = Cmd.kill_group(2_000_000_000)
    assert status != 0
  end

  defp read_pids(file) do
    case File.read(file) do
      {:ok, contents} -> String.split(contents, "\n", trim: true)
      {:error, :enoent} -> []
    end
  end

  defp gone?(pid) do
    {state, _code} = System.cmd("/bin/ps", ["-o", "stat=", "-p", pid])
    String.trim(state) == "" or String.starts_with?(String.trim(state), "Z")
  end

  defp kill(pid), do: System.cmd("/bin/kill", ["-KILL", pid], stderr_to_stdout: true)
end
