defmodule Ontic.Fleet.Copies.Commits do
  @moduledoc """
  What only the Git checkouts of this temporary machine have (ontic.platform.copy_commits), for
  the owner before its end: branches with commits that origin does not have, changes that are not
  committed, and stashes. It lists them and changes nothing, also no index.

  The checkouts are those of `Ontic.Repos.Catalog`, of the projects, and the ones sessions ran in.
  Origin counts as it was at the last fetch or push from here. A branch is not listed when a pull
  request with its last commit merged, or when merging it into origin's default branch would
  change nothing there, as after a squash.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Ops.Cmd
  alias Ontic.{Projects, Repo, Worktrees}
  alias Ontic.Repos.Catalog
  alias Ontic.Sessions.Session
  alias Ontic.Worktrees.{Diff, Inventory}

  @timeout to_timeout(second: 30)

  @typedoc "`name` is the branch or the folder of a worktree. Of stashes it is how many."
  @type item :: %{
          kind: :branch | :changes | :stash | :unread,
          repo: Path.t(),
          name: String.t(),
          commit: String.t() | nil
        }

  @doc "All of it, as it is now. It runs Git in each checkout, so it can take a while."
  @spec look() :: [item()]
  def look, do: Enum.flat_map(repos(), &in_repo/1)

  defp repos do
    sessions =
      Repo.all(from s in Session, distinct: true, select: {s.cwd, s.worktree})

    folders =
      Enum.map(Catalog.list(), & &1.path) ++
        Enum.map(Projects.list(include_archived: true), & &1.workdir) ++
        Enum.flat_map(sessions, &Tuple.to_list/1)

    for("/" <> _ = folder <- folders, uniq: true, do: folder)
    |> Enum.flat_map(fn folder ->
      case Worktrees.common_dir(folder) do
        {:ok, common} -> [{common, folder}]
        :error -> []
      end
    end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.map(fn {common, folder} ->
      if Path.basename(common) == ".git", do: Path.dirname(common), else: folder
    end)
    |> Enum.sort()
  end

  defp in_repo(repo) do
    trees = Inventory.list(repo)
    branches(repo, trees) ++ Enum.flat_map(trees, &changes(repo, &1)) ++ stashes(repo)
  end

  defp branches(repo, trees) do
    detached =
      for %{branch: nil, sha: "" <> _ = sha, path: path} <- trees, do: {Path.basename(path), sha}

    with {:ok, refs} <-
           git(repo, ["for-each-ref", "--format=%(refname:short) %(objectname)", "refs/heads"]),
         heads =
           for(line <- lines(refs), [name, sha] <- [String.split(line, " ")], do: {name, sha}) ++
             detached,
         {:ok, missing} <- missing(repo, heads) do
      base = Diff.base(repo)

      for {name, sha} <- heads,
          Enum.any?(missing, &String.starts_with?(&1, sha)),
          not Worktrees.merged_head?(sha),
          not there?(repo, base, sha),
          do: item(:branch, repo, name, sha)
    else
      :error -> [item(:unread, repo, Path.basename(repo))]
    end
  end

  # The commits that no branch of origin has.
  defp missing(_repo, []), do: {:ok, []}

  defp missing(repo, heads) do
    args = ["rev-list"] ++ Enum.uniq(for {_name, sha} <- heads, do: sha) ++ ["--not", "--remotes"]
    with {:ok, text} <- git(repo, args), do: {:ok, lines(text)}
  end

  # Git writes what it merges, so it does that in a folder of its own, which goes again.
  defp there?(repo, base, sha) do
    scratch = Path.join(System.tmp_dir!(), "ontic-merge-#{System.unique_integer([:positive])}")
    File.mkdir_p!(scratch)

    try do
      with {:ok, tree} <- git(repo, ["rev-parse", "--verify", "--quiet", base <> "^{tree}"]),
           {:ok, common} <- Worktrees.common_dir(repo),
           env = [
             {"GIT_OBJECT_DIRECTORY", scratch},
             {"GIT_ALTERNATE_OBJECT_DIRECTORIES", Path.join(common, "objects")}
           ],
           args = ["-C", repo, "merge-tree", "--write-tree", base, sha],
           "/" <> _ = exe <- System.find_executable("git"),
           {:ok, {merged, 0}} <- Cmd.run_group(exe, args, timeout: @timeout, env: env) do
        String.trim(tree) == String.trim(merged)
      else
        _no_base_or_conflict -> false
      end
    after
      File.rm_rf(scratch)
    end
  end

  defp changes(repo, %{path: path}) do
    case git(path, ["status", "--porcelain", "--untracked-files=normal"]) do
      {:ok, ""} -> []
      {:ok, _changes} -> [item(:changes, repo, path)]
      :error -> if File.dir?(path), do: [item(:unread, repo, path)], else: []
    end
  end

  defp stashes(repo) do
    case git(repo, ["stash", "list", "--format=%gd"]) do
      {:ok, text} when text != "" ->
        [item(:stash, repo, text |> lines() |> length() |> to_string())]

      _none ->
        []
    end
  end

  defp git(dir, args) do
    args = ["--no-optional-locks", "-C", dir | args]

    case Cmd.run_leaf("git", args, timeout: @timeout, max_bytes: 64 * 1024 * 1024) do
      {:ok, {text, 0}} -> {:ok, text}
      _failed -> :error
    end
  end

  defp lines(text), do: String.split(text, "\n", trim: true)
  defp item(kind, repo, name, sha \\ nil), do: %{kind: kind, repo: repo, name: name, commit: sha}
end
