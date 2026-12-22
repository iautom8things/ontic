defmodule Ontic.Ops.TestLockTest do
  # bin/ontic-test-lock in a scratch checkout of its own, so these locks never
  # meet the one this run holds on the real checkout.
  use ExUnit.Case, async: true

  @moduletag :ops

  @script Path.expand("../../../bin/ontic-test-lock", __DIR__)

  setup do
    repo = Ontic.TestTmp.physical_dir!("test-lock")
    {_, 0} = System.cmd("git", ["init", "-q"], cd: repo)
    File.mkdir_p!(Path.join(repo, "bin"))
    File.cp!(@script, Path.join(repo, "bin/ontic-test-lock"))
    %{repo: repo}
  end

  @tag spec: "ontic.deploy.req.gate_holds_test_runs"
  test "a gate waits for the running test run, and a new test run waits for the gate", %{
    repo: repo
  } do
    test_run = lock(repo, ["shared"])
    assert line(test_run) == "locked"

    gate =
      lock(repo, ["exclusive", "sh", "-c", "echo lock=$ONTIC_TEST_LOCK; read go; echo done"],
        ONTIC_TEST_LOCK_TIMEOUT: "60"
      )

    assert line(gate) ==
             "ontic-test-lock: holding new test runs and waiting for the ones running in #{repo}"

    Port.close(test_run)
    assert line(gate) =~ ~r/^ontic-test-lock: holding test runs in every worktree after waiting/
    assert line(gate) == "lock=held"

    next_run = lock(repo, ["shared"])

    assert line(next_run) =~
             ~r/^ontic-test-lock: waiting for the ship gate \(pid \d+ in #{Regex.escape(repo)} since \d\d:\d\d UTC\) to finish before these tests start$/

    refute_received {^next_run, {:data, {:eol, "locked"}}}

    Port.command(gate, "go\n")
    assert line(gate) == "done"
    assert_receive {^gate, {:exit_status, 0}}
    assert line(next_run) == "locked"
  end

  @tag spec: "ontic.deploy.req.gate_holds_test_runs"
  test "a gate whose wait runs out exits 75, names the checkout and never runs its command", %{
    repo: repo
  } do
    test_run = lock(repo, ["shared"])
    assert line(test_run) == "locked"
    marker = Path.join(repo, "ran")

    {output, 75} =
      System.cmd(Path.join(repo, "bin/ontic-test-lock"), ["exclusive", "touch", marker],
        cd: repo,
        env: [{"ONTIC_TEST_LOCK", nil}, {"ONTIC_TEST_LOCK_TIMEOUT", "0"}],
        stderr_to_stdout: true
      )

    assert output ==
             "ontic-test-lock: test runs still running after 0 s in #{repo}; touch #{marker} did not start\n"

    refute File.exists?(marker)
  end

  @tag spec: "ontic.deploy.req.gate_holds_test_runs"
  test "a run inside a gate holds nothing, and outside a checkout nothing locks", %{repo: repo} do
    gate = lock(repo, ["exclusive", "sh", "-c", "echo started; read go"])
    assert line(gate) =~ "ontic-test-lock: holding test runs in every worktree"
    assert line(gate) == "started"
    assert line(lock(repo, ["shared"], ONTIC_TEST_LOCK: "held")) == "locked"

    loose = Ontic.TestTmp.physical_dir!("test-lock-loose")
    File.mkdir_p!(Path.join(loose, "bin"))
    File.cp!(@script, Path.join(loose, "bin/ontic-test-lock"))
    assert line(lock(loose, ["shared"])) == "locked"

    assert {"ran\n", 0} =
             System.cmd(Path.join(loose, "bin/ontic-test-lock"), ["exclusive", "echo", "ran"])
  end

  defp lock(repo, args, env \\ []) do
    env =
      %{"ONTIC_TEST_LOCK" => false}
      |> Map.merge(Map.new(env, fn {name, value} -> {to_string(name), value} end))
      |> Enum.map(fn
        {name, false} -> {String.to_charlist(name), false}
        {name, value} -> {String.to_charlist(name), String.to_charlist(value)}
      end)

    Port.open({:spawn_executable, Path.join(repo, "bin/ontic-test-lock")}, [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      line: 4096,
      args: args,
      cd: repo,
      env: env
    ])
  end

  defp line(port) do
    assert_receive {^port, {:data, {:eol, line}}}
    line
  end
end
