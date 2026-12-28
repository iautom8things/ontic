defmodule Ontic.Ops.LastChildren do
  @moduledoc """
  Ends the outside commands still running once Ontic's own processes have stopped
  (ontic.platform.stop_in_seconds).

  A session tells its agent to stop and does not wait for it. erlexec stops right after
  Ontic. Its helper program may miss that its last child ended and then holds the stop
  up for ten seconds.
  """

  # Longer than any child's `:kill_timeout`, after which erlexec kills it.
  @limit_ms 6_000

  # erlexec's helper kills a late child only in a pause of 100 ms without a question.
  @ask_every_ms 200

  @doc "Stops every child and returns once all have ended, at the latest after `limit_ms`."
  @spec stop(pos_integer()) :: :ok
  def stop(limit_ms \\ @limit_ms) do
    # In a process of its own, as erlexec's answer can take longer than the limit.
    {pid, ref} = spawn_monitor(&stop_all/0)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    after
      limit_ms ->
        Process.exit(pid, :kill)
        Process.demonitor(ref, [:flush])
        :ok
    end
  end

  # Every round asks again for all that are left. A second stop changes nothing while the
  # child still has time. Once that is over it kills, which erlexec 2.6.3 forgets when it
  # wakes in the very microsecond of the deadline. That was 1 stop of 240 in a trial.
  defp stop_all do
    case :exec.which_children() do
      [] ->
        :ok

      left ->
        Enum.each(left, &:exec.stop/1)
        Process.sleep(@ask_every_ms)
        stop_all()
    end
  catch
    :exit, _reason -> :ok
  end
end
