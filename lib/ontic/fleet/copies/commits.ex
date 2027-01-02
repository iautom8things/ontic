defmodule Ontic.Fleet.Copies.Commits do
  @moduledoc """
  What only the Git checkouts of this temporary machine have (ontic.platform.copy_commits), for
  the owner before its end: branches with commits that origin does not have, changes that are not
  committed, and stashes. It lists them and changes nothing, also no index. Only `push/2`, a tap
  of the owner, sends branches it listed.

  The checkouts are those of `Ontic.Repos.Catalog`, of the projects, the ones sessions ran in, and
  those in the folders of agents (`Ontic.Fleet.Copies.Folders`).
  Origin counts as it was at the last fetch or push from here. A branch is not listed when a pull
  request with its last commit merged, or when merging it into origin's default branch would
  change nothing there, as after a squash.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.Folders
  alias Ontic.Git.Inert
  alias Ontic.Ops.Cmd
  alias Ontic.{Projects, Repo, Worktrees}
  alias Ontic.Repos.Catalog
  alias Ontic.Sessions.Session
  alias Ontic.Worktrees.{Diff, Inventory}

  @timeout to_timeout(second: 30)
  # A check before the push can take minutes.
  @push_ms to_timeout(minute: 10)

  @typedoc "`name` is the branch or the folder of a worktree. Of stashes it is how many."
  @type item :: %{
          kind: :branch | :detached | :changes | :stash | :unread,
          repo: Path.t(),
          name: String.t(),
          commit: String.t() | nil
        }

  @doc "All of it, as it is now. It runs Git in each checkout, so it can take a while."
  @spec look() :: [item()]
  def look, do: Enum.flat_map(repos(), &in_repo/1)

  @doc """
  Pushes the branches of `items`, all of one repo, to origin, each as far as it was listed. It
  forces nothing. Answers Git's own words when it refuses.
  """
  @spec push(Path.t(), [item()]) :: :ok | {:error, String.t()}
  def push(repo, items) do
    refs = for %{kind: :branch, name: name, commit: sha} <- items, do: "#{sha}:refs/heads/#{name}"
    env = [{"GIT_TERMINAL_PROMPT", "0"}, {"GIT_SSH_COMMAND", "ssh -o BatchMode=yes"}]

    with [_ | _] <- refs,
         "/" <> _ = exe <- System.find_executable("git"),
         args = ["-C", repo, "push", "origin" | refs],
         {:ok, {_out, 0}} <- Cmd.run_group(exe, args, timeout: @push_ms, env: env) do
      :ok
    else
      {:ok, {out, _code}} -> {:error, "Git said: #{refusal(out)}"}
      _none_or_late -> {:error, "Git did not finish."}
    end
  end

  # Git's hints come last, and say less.
  defp refusal(out) do
    lines = for line <- lines(out), not String.starts_with?(line, "hint:"), do: String.trim(line)
    named = Enum.find(lines, &String.contains?(&1, ["rejected", "fatal:", "error:"]))
    String.slice(named || List.last(lines) || "nothing", 0, 200)
  end

  defp repos do
    sessions =
      Repo.all(from s in Session, distinct: true, select: {s.cwd, s.worktree})

    folders =
      Enum.map(Catalog.list(), & &1.path) ++
        Enum.map(Projects.list(include_archived: true), & &1.workdir) ++
        Enum.flat_map(sessions, &Tuple.to_list/1) ++ Folders.clones()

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
      for %{branch: nil, sha: "" <> _ = sha, path: path} <- trees, do: {:detached, path, sha}

    with {:ok, refs} <-
           git(repo, ["for-each-ref", "--format=%(refname:short) %(objectname)", "refs/heads"]),
         heads =
           for(
             line <- lines(refs),
             [name, sha] <- [String.split(line, " ")],
             do: {:branch, name, sha}
           ) ++
             detached,
         {:ok, missing} <- missing(repo, heads) do
      base = Diff.base(repo)

      for {kind, name, sha} <- heads,
          Enum.any?(missing, &String.starts_with?(&1, sha)),
          not Worktrees.merged_head?(sha),
          not there?(repo, base, sha),
          do: item(kind, repo, name, sha)
    else
      :error -> [item(:unread, repo, Path.basename(repo))]
    end
  end

  # The commits that no branch of origin has.
  defp missing(_repo, []), do: {:ok, []}

  defp missing(repo, heads) do
    args =
      ["rev-list"] ++
        Enum.uniq(for {_kind, _name, sha} <- heads, do: sha) ++ ["--not", "--remotes"]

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
             | Inert.env()
           ],
           {:ok, flags} <- Inert.flags(repo),
           args = flags ++ ["-C", repo, "merge-tree", "--write-tree", base, sha],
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
    status = ~w(status --porcelain --untracked-files=normal)

    case with({:ok, flags} <- Inert.flags(path), do: git(path, status, flags)) do
      {:ok, ""} -> []
      {:ok, _changes} -> [item(:changes, repo, path)]
      _error -> if File.dir?(path), do: [item(:unread, repo, path)], else: []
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

  defp git(dir, args, flags \\ Inert.flags()) do
    opts = [max_bytes: 64 * 1024 * 1024, env: Inert.env()]

    with {:error, _failure} <-
           Worktrees.run("git " <> hd(args), "git", flags ++ args, dir, @timeout, opts),
         do: :error
  end

  defp lines(text), do: String.split(text, "\n", trim: true)
  defp item(kind, repo, name, sha \\ nil), do: %{kind: kind, repo: repo, name: name, commit: sha}
end
