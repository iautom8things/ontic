defmodule Ontic.Worktrees.Inventory do
  @moduledoc """
  A repo's git worktrees, read straight from git's files with no command
  (ontic.worktrees.inventory): the primary checkout from `<common>/HEAD`,
  and each linked one from `<common>/worktrees/<name>/HEAD`, `gitdir` and
  `locked`. A detached checkout reads `branch: nil` with its short sha. A
  bare repo, which has no checkout of its own, lists nothing, and a
  registration whose folder is gone or put away is left out. Nothing is cached, so a
  worktree made in a terminal shows on the next read.

  `for_project/1` lists the worktrees of a project's repo with what runs in
  each: its project's open threads bound there, the workers whose worktree
  it is, their active PR watches, whether a session is live in it and
  whether Ontic made it (`Ontic.Worktrees.ontic_made/1`). The
  repo is the project's catalog entry, or else its working folder when that
  is a git checkout, and only when the repo's domain under
  `Ontic.Repos.Domain` is the project's; a worker from the other domain
  never shows (ontic.worktrees.domain_isolation).
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Repo, Worktrees}
  alias Ontic.Projects.Project
  alias Ontic.PrWatcher.Watch
  alias Ontic.Repos.{Domain, GitMeta}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker

  @type entry :: %{
          path: Path.t(),
          name: String.t(),
          branch: String.t() | nil,
          sha: String.t() | nil,
          primary?: boolean(),
          locked?: boolean()
        }

  @type row :: %{
          required(:entry) => entry(),
          required(:threads) => [Thread.t()],
          required(:workers) => [Worker.t()],
          required(:prs) => [Watch.t()],
          required(:live?) => boolean(),
          required(:ontic?) => boolean()
        }

  @doc "The worktrees of the repo at `repo` (any of its checkouts), primary first, then by name."
  @spec list(Path.t()) :: [entry()]
  def list(repo) do
    case Worktrees.common_dir(repo) do
      {:ok, common} -> primary(common) ++ linked(common)
      :error -> []
    end
  end

  # A bare repo's common dir is the repo itself, not a .git under a checkout.
  defp primary(common) do
    if Path.basename(common) == ".git" do
      path = Path.dirname(common)
      [head(Path.join(common, "HEAD"), %{path: path, name: Path.basename(path), primary?: true})]
    else
      []
    end
  end

  defp linked(common) do
    dir = Path.join(common, "worktrees")

    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.flat_map(&registration(Path.join(dir, &1)))
        |> Enum.sort_by(&{&1.branch || "", &1.name})

      {:error, _} ->
        []
    end
  end

  defp registration(dir) do
    with {:ok, gitdir} <- File.read(Path.join(dir, "gitdir")),
         path = gitdir |> String.trim() |> Path.expand(dir) |> Path.dirname(),
         true <- File.dir?(path) and not Worktrees.put_away?(path),
         %{} = entry <- head(Path.join(dir, "HEAD"), %{path: path, name: Path.basename(path)}) do
      [Map.merge(entry, %{primary?: false, locked?: File.exists?(Path.join(dir, "locked"))})]
    else
      _ -> []
    end
  end

  defp head(file, entry) do
    head =
      case File.read(file) do
        {:ok, text} -> String.trim(text)
        {:error, _} -> ""
      end

    {branch, sha} =
      case head do
        "ref: refs/heads/" <> branch -> {branch, nil}
        "ref: " <> _other -> {nil, nil}
        sha -> {nil, String.slice(sha, 0, 7)}
      end

    Map.merge(%{locked?: false, primary?: false, branch: branch, sha: sha}, entry)
  end

  @doc """
  The checkout of `project`'s repo: its catalog entry's path, or else its
  working folder when that is a git checkout, either one only when the
  repo's domain is the project's. Nil otherwise.
  """
  @spec repo(Project.t()) :: Path.t() | nil
  def repo(%Project{} = project) do
    case project.repo_key && Ontic.Repos.by_key(project.repo_key) do
      %{path: path, domain: domain} ->
        if domain == project.domain, do: Path.expand(path)

      _ ->
        workdir(project)
    end
  end

  defp workdir(%Project{workdir: "/" <> _ = workdir, domain: domain}) do
    with {:ok, meta} <- GitMeta.read(workdir),
         {^domain, _source} <- Domain.classify(meta.path, meta.remote_owner, boards()) do
      meta.path
    else
      _ -> nil
    end
  end

  defp workdir(_project), do: nil

  defp boards, do: Ontic.Bw.Boards.entries()

  @doc """
  The project's worktrees with what runs in each (`t:row/0`), and its
  threads still waiting on a worktree (`pending`, setting up or failed).
  `{:error, :no_repo}` when the project has no repo in its domain.
  """
  @spec for_project(Project.t()) ::
          {:ok, %{repo: Path.t(), rows: [row()], pending: [Thread.t()]}} | {:error, :no_repo}
  def for_project(%Project{} = project) do
    case repo(project) do
      nil -> {:error, :no_repo}
      repo -> {:ok, rows(project, repo, list(repo))}
    end
  end

  defp rows(project, repo, entries) do
    paths = Enum.map(entries, & &1.path)

    threads =
      Repo.all(
        from t in Thread,
          where: t.project_id == ^project.id and is_nil(t.archived_at),
          where: t.worktree in ^paths or (is_nil(t.worktree) and not is_nil(t.worktree_state)),
          order_by: [desc: t.inserted_at]
      )

    {bound, pending} = Enum.split_with(threads, & &1.worktree)

    workers =
      Repo.all(
        from w in Worker,
          where: w.worktree in ^paths and (w.domain == ^project.domain or is_nil(w.domain)),
          order_by: [desc: w.inserted_at]
      )

    prs = prs(Enum.map(workers, & &1.ticket_ref), Enum.map(bound, & &1.id))

    live =
      Repo.all(
        from s in Session,
          where: s.status != :ended and (s.cwd in ^paths or s.worktree in ^paths),
          select: [s.cwd, s.worktree]
      )
      |> List.flatten()
      |> MapSet.new()

    made = Worktrees.ontic_made(paths)

    rows =
      for entry <- entries do
        threads = Enum.filter(bound, &(&1.worktree == entry.path))
        workers = Enum.filter(workers, &(&1.worktree == entry.path))
        targets = MapSet.new(Enum.map(threads, &{:thread, &1.id}) ++ worker_targets(workers))

        %{
          entry: entry,
          threads: threads,
          workers: workers,
          prs: Enum.filter(prs, &MapSet.member?(targets, {&1.target_kind, &1.target_ref})),
          live?: MapSet.member?(live, entry.path),
          ontic?: MapSet.member?(made, entry.path)
        }
      end

    %{repo: repo, rows: rows, pending: pending}
  end

  defp worker_targets(workers), do: Enum.map(workers, &{:worker, &1.ticket_ref})

  defp prs([], []), do: []

  defp prs(refs, thread_ids) do
    Repo.all(
      from w in Watch,
        where: w.status == :active,
        where:
          (w.target_kind == :worker and w.target_ref in ^refs) or
            (w.target_kind == :thread and w.target_ref in ^thread_ids),
        order_by: [asc: w.pr_number]
    )
  end
end
