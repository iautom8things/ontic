defmodule Ontic.PrWatcher.Opened do
  @moduledoc """
  Notices the pull request a chat or a helper opened, so its thread gets a PR watch by
  itself (ontic.workers.pr_watch_opened). A worker's own goes through `Ontic.Workers.Track`,
  and comes here only when the output lost its address (ontic.workers.pr_watch).

  `Ontic.Runtime.Session` hands it each call that completed, with the raw input and output.
  Claude reports every command a REPL script runs as a call of its own, with its own output,
  so a script needs no reading here, however late its results come.

  `gh` prints a long hint after the address, so a command that keeps only the last lines
  loses it. Then the repo and the branch the create names, or those of the folder it went to,
  say which pull request to ask GitHub for, once.
  """
  require Logger

  alias Ontic.{PrWatcher, ThreadGroups, Workers, Worktrees}
  alias Ontic.PrWatcher.Watch
  alias Ontic.Sessions.Session
  alias Ontic.Usage.WorkLinks
  alias Ontic.Workers.Track

  @git_timeout 5_000

  @doc """
  Watches the pull request that `call` of `session` opened, beside the session, so the turn
  never waits for it and never fails with it. Any other call does nothing. A create that
  gave no watch leaves one line in the log. For a worker it puts the number on its row too.
  """
  @spec note(Session.t(), map() | nil) :: :ok
  def note(%Session{kind: kind} = session, %{name: name, input: %{} = input, output: output})
      when kind in [:chat, :helper, :worker] do
    command = input["command"] || input["cmd"]

    if Track.shell?(name) do
      case Track.opened(command, output) do
        [] -> unnamed(session, Track.unnamed(command, output))
        _opened when kind == :worker -> :ok
        opened -> for {slug, number} <- opened, do: beside(session, &watch(&1, slug, number))
      end
    end

    :ok
  end

  def note(_session, _call), do: :ok

  defp unnamed(_session, nil), do: :ok
  defp unnamed(session, {:none, why}), do: beside(session, fn _target -> {:error, why} end)

  defp unnamed(%{kind: :worker} = session, {:look, creates}),
    do: for(create <- creates, do: beside(session, &find_own(&1, create)))

  defp unnamed(session, {:look, creates}),
    do: for(create <- creates, do: beside(session, &find(&1, create)))

  # A helper ends when it answers, so the thread that asked for it hears the news.
  defp beside(session, fun) do
    Task.Supervisor.start_child(Ontic.Ops.Health.Tasks, fn ->
      result =
        try do
          case ThreadGroups.target_of(session) do
            nil -> {:error, "it belongs to no thread"}
            target -> fun.(target)
          end
        rescue
          error -> {:error, Exception.message(error)}
        end

      case result do
        {:error, why} ->
          Logger.warning("no PR watch for a gh pr create in session #{session.id}: #{why}")

        {:ok, %Watch{repo_slug: repo, pr_number: number}} ->
          WorkLinks.opened!(session.id, repo, number, DateTime.utc_now())

        _watched ->
          :ok
      end
    end)
  end

  defp watch(target, slug, number) do
    with {:error, why} <- PrWatcher.watch_opened(target, slug, number),
         do: {:error, "#{slug}##{number}: #{why}"}
  end

  defp find(target, %{repo: repo, branch: branch, folder: folder}) do
    with {:ok, slug} <- repo(repo, folder),
         {:ok, branch} <- branch(branch, folder),
         do: PrWatcher.watch_branch(target, slug, branch)
  end

  # A worker works in its worktree, so a create that does not say where it ran ran there.
  defp find_own({:worker, ref} = target, %{repo: repo, branch: branch, folder: folder}) do
    folder = if folder == :unsure, do: worktree(ref), else: folder

    with {:ok, slug} <- repo(repo, folder),
         {:ok, branch} <- branch(branch, folder),
         {:ok, number} <- PrWatcher.open_number(target, slug, branch) do
      moves = [{:stage, :pr_open}, {:pr, number}, {:pr_repo, slug}]
      Workers.apply_moves(ref, moves, DateTime.utc_now())
    end
  end

  defp worktree(ref) do
    with %{worktree: worktree} <- Workers.get(ref), do: worktree
  end

  defp repo("" <> slug, _folder), do: {:ok, slug}

  # With more than one remote, gh takes the one somebody set with `gh repo set-default`, else the
  # first by its own order.
  defp repo(nil, "/" <> _ = folder) do
    with {:ok, "" <> names} <- git(folder, ~w(remote)),
         [_ | _] = remotes <- names |> String.split() |> Enum.flat_map(&remote(folder, &1)) do
      chosen = Enum.find_value(remotes, & &1.chosen)
      {:ok, chosen || Enum.min_by(remotes, &order(&1.name)).slug}
    else
      _unsure -> {:error, "its output names no pull request, and its repo is not sure"}
    end
  end

  defp repo(_repo, _folder),
    do: {:error, "its output names no pull request, and its repo is not sure"}

  defp remote(folder, name) do
    with {:ok, url} <- git(folder, ["remote", "get-url", name]),
         {:ok, slug, _number} <- PrWatcher.parse_repo(String.trim(url)),
         {:ok, set} <-
           git(folder, ["config", "--default", "", "--get", "remote.#{name}.gh-resolved"]) do
      [%{name: name, slug: slug, chosen: chosen(String.trim(set), slug)}]
    else
      _no_github -> []
    end
  end

  defp chosen("base", slug), do: slug

  defp chosen(set, _slug) do
    with {:ok, slug, _number} <- PrWatcher.parse_repo(set), do: slug, else: (_none -> nil)
  end

  defp order(name), do: Enum.find_index(~w(upstream github origin), &(&1 == name)) || 3

  defp branch("" <> branch, _folder), do: {:ok, branch}

  defp branch(nil, "/" <> _ = folder) do
    with {:ok, output} <- git(folder, ~w(branch --show-current)),
         "" <> _ = branch when branch != "" <- String.trim(output) do
      {:ok, branch}
    else
      _unsure -> {:error, "its output names no pull request, and its branch is not sure"}
    end
  end

  defp branch(_branch, _folder),
    do: {:error, "its output names no pull request, and its branch is not sure"}

  defp git(folder, args) do
    if File.dir?(folder),
      do: Worktrees.run("git " <> hd(args), "git", args, folder, @git_timeout),
      else: :gone
  end
end
