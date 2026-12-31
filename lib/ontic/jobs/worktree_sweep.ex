defmodule Ontic.Jobs.WorktreeSweep do
  @moduledoc """
  Puts away the worktrees nobody has used for 3 days, daily at 04:40 host
  local time, in each repo Ontic lists and in the one of each project
  (ontic.worktrees.put_away). It loads that list first, since nothing else
  may have since a restart.

  With `only: "merged"`, every 30 minutes, it puts away those whose pull request
  merged over 2 hours ago and those of workers that were stopped over 12 hours ago
  (ontic.worktrees.put_away_finished).

  With `only: "trash"`, every 15 minutes, it empties what was put away over 12 hours ago,
  and more when that takes over 10 GB or the disk is short (ontic.worktrees.trash).

  Without a `wt` command on the tool path it does nothing, since a worktree
  that git removes does not come back with its files.
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  alias Ontic.Ops.Disk
  alias Ontic.{Projects, Repos, Worktrees}

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(hour: 1)

  @impl Oban.Worker
  def perform(%{args: args}) do
    if Worktrees.wt?(), do: sweep(args), else: :ok
  end

  defp sweep(%{"only" => "merged"}),
    do: with({:ok, repos} <- repos(), do: Worktrees.sweep_finished(repos))

  defp sweep(%{"only" => "trash"}),
    do: with({:ok, repos} <- repos(), do: Worktrees.Trash.empty(repos))

  defp sweep(_all), do: with({:ok, repos} <- repos(), do: Enum.each(repos, &Worktrees.sweep/1))

  defp repos do
    with :ok <- Repos.Catalog.ensure_loaded(to_timeout(minute: 1)),
         do: {:ok, Enum.uniq_by(listed() ++ of_projects(), &folder/1)}
  end

  defp listed, do: Enum.map(Repos.list(), & &1.path)

  # The scan behind that list looks only in the folders the host names and goes through no
  # symlink, so it can miss the repo of a project.
  defp of_projects do
    for %{workdir: "" <> path} <- Projects.list(as: :owner),
        {:ok, _common} <- [Worktrees.common_dir(path)],
        do: path
  end

  # A symlink gives one repo two paths.
  defp folder(repo) do
    with {:ok, common} <- Worktrees.common_dir(repo), {:ok, real} <- Disk.realpath(common) do
      real
    else
      _none -> repo
    end
  end
end
