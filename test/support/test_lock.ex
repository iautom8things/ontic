defmodule Ontic.TestLock do
  @moduledoc """
  The hold test/test_helper.exs takes before ExUnit starts: bin/ontic-test-lock
  shared, opened as a port by a process of its own, so a ship gate never runs
  its tests while this run's tests run (ontic.deploy.req.gate_holds_test_runs).
  The hold ends when this BEAM exits and closes the port. Test runs this one
  starts find ONTIC_TEST_LOCK=held and hold nothing.
  """

  @script Path.expand("../../bin/ontic-test-lock", __DIR__)

  @doc """
  Waits until no ship gate runs, printing what it waits on, and holds the
  lock for the rest of the run. A helper that fails leaves the run unheld
  with a warning.
  """
  def hold! do
    parent = self()
    {pid, ref} = spawn_monitor(fn -> open(parent) end)

    receive do
      {:test_lock_held, ^pid} ->
        Process.demonitor(ref, [:flush])
        System.put_env("ONTIC_TEST_LOCK", "held")

      {:DOWN, ^ref, :process, ^pid, reason} ->
        IO.warn(
          "bin/ontic-test-lock gave no hold (#{inspect(reason)}); a ship gate may run beside these tests"
        )
    end
  end

  defp open(parent) do
    port =
      Port.open({:spawn_executable, @script}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        line: 4096,
        args: ["shared"]
      ])

    wait(port, parent)
  end

  defp wait(port, parent) do
    receive do
      {^port, {:data, {:eol, "locked"}}} ->
        send(parent, {:test_lock_held, self()})
        hold(port)

      {^port, {:data, {_, line}}} ->
        IO.puts(line)
        wait(port, parent)

      {^port, {:exit_status, status}} ->
        exit({:exit_status, status})
    end
  end

  defp hold(port) do
    receive do
      {^port, {:exit_status, _}} -> :ok
      {^port, _} -> hold(port)
    end
  end
end
