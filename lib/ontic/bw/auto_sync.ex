defmodule Ontic.Bw.AutoSync do
  @moduledoc """
  Keeps the ticket boards of this machine in step with their remote, so two
  machines see the same tickets without anybody pressing Sync. `Ontic.Jobs.SharedSync`
  calls it every five minutes.

  It takes only a board that was synced before (it knows origin's beadwork
  branch). The first sync publishes a board, so that stays with a person.

  A board that fails waits 10 minutes, then 20, 40 and at most an hour. That
  is what an offline machine does, so it writes no warning. `Ontic.Bw.sync/3` runs
  one sync of a board at a time, and a sync that somebody started counts for both.
  """
  alias Ontic.Bw
  alias Ontic.Bw.{Boards, Provision}

  require Logger

  @first_wait 600
  @longest_wait 3600

  @doc """
  Syncs each shared board that is not waiting after a failure. `now` is in
  seconds. `sync` syncs the board at a path.
  """
  @spec run(integer(), (Path.t() -> {:ok, term()} | {:error, term()})) :: :ok
  def run(now \\ System.monotonic_time(:second), sync \\ &Bw.sync({:system, :bridge}, &1)) do
    waits = :persistent_term.get(__MODULE__, %{})

    left =
      for %{path: path} <- Boards.entries(),
          wait = next(waits[path], path, now, sync),
          into: %{},
          do: {path, wait}

    if left != waits, do: :persistent_term.put(__MODULE__, left)
    :ok
  end

  # nil for a board that is in step, else how long it waits and until when.
  defp next({_seconds, until} = wait, _path, now, _sync) when now < until, do: wait

  defp next(wait, path, now, sync) do
    with true <- shared?(path), {:error, reason} <- sync.(path) do
      seconds = if wait, do: min(elem(wait, 0) * 2, @longest_wait), else: @first_wait
      Logger.info("board #{path} not synced, next try in #{seconds}s: #{inspect(reason)}")
      {seconds, now + seconds}
    else
      _in_step_or_private -> nil
    end
  end

  defp shared?(path) do
    ref = "refs/remotes/origin/beadwork"
    match?({:ok, _sha}, Provision.git(path, ["rev-parse", "--verify", "--quiet", ref]))
  end
end
