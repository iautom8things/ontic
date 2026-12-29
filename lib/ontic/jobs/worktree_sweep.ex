defmodule Ontic.Jobs.WorktreeSweep do
  @moduledoc """
  Puts away the worktrees nobody has used for 3 days, daily at 04:40 host
  local time, in each repo Ontic lists (ontic.worktrees.put_away). It loads
  that list first, since nothing else may have since a restart.

  With `only: "merged"`, every 30 minutes, it puts away the workers' worktrees
  whose pull request merged over 2 hours ago (ontic.worktrees.put_away_merged).

  Without a `wt` command on the tool path it does nothing, since a worktree
  that git removes does not come back with its files.
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  alias Ontic.{Repos, Worktrees}

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(hour: 1)

  @impl Oban.Worker
  def perform(%{args: args}) do
    if Worktrees.wt?(), do: sweep(args), else: :ok
  end

  defp sweep(%{"only" => "merged"}), do: Worktrees.sweep_merged()

  defp sweep(_all) do
    with :ok <- Repos.Catalog.ensure_loaded(to_timeout(minute: 1)),
         do: Enum.each(Repos.list(), &Worktrees.sweep(&1.path))
  end
end
