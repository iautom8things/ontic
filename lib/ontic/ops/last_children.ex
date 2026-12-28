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

  defp stop_all do
    Enum.each(:exec.which_children(), &:exec.stop/1)
    wait()
  catch
    :exit, _reason -> :ok
  end

  defp wait do
    if :exec.which_children() != [] do
      Process.sleep(@ask_every_ms)
      wait()
    end
  end
end
