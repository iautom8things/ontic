defmodule Ontic.Bw.Boards do
  @moduledoc "Board domains from configuration and the owner's saved choices."

  import Ecto.Query, only: [from: 2]

  alias Ontic.Bw.{Board, Links}
  alias Ontic.Ops.Disk
  alias Ontic.Projects.Project
  alias Ontic.Repo

  @doc """
  Configured boards followed by added boards, including paths unavailable on
  disk. A board shows its labeled tickets on Home (`watch_on_home`) when
  configuration lists it or any of its rows asks to. A project's companion
  board sits in a folder named by the project's id, so it goes by the
  project's name.
  """
  def entries do
    configured =
      Ontic.Env.get(Ontic.Bw, [])
      |> Keyword.get(:boards, [])
      |> Enum.map(fn
        {path, domain} -> {Path.expand(path), domain, true, true}
        path -> {Path.expand(path), :personal, true, true}
      end)

    added =
      Repo.all(from b in Board, order_by: [asc: b.inserted_at])
      |> Enum.map(&{Path.expand(&1.path), &1.domain, false, &1.watch_on_home})

    entries = configured ++ added
    by_path = Enum.group_by(entries, &elem(&1, 0))
    names = companion_names(Map.keys(by_path))

    {boards, _slugs} =
      entries
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.map_reduce(MapSet.new(), fn {path, _, configured?, _}, slugs ->
        rows = Map.fetch!(by_path, path)
        domain = if Enum.all?(rows, &(elem(&1, 1) == :work)), do: :work, else: :personal
        watch_on_home = Enum.any?(rows, &elem(&1, 3))

        folder = Path.basename(path)
        base = String.downcase(folder)

        slug =
          if MapSet.member?(slugs, base) do
            parent = path |> Path.dirname() |> Path.basename() |> String.downcase()
            available_slug(parent <> "-" <> base, slugs)
          else
            base
          end

        {%{
           path: path,
           domain: domain,
           configured?: configured?,
           watch_on_home: watch_on_home,
           slug: slug,
           name: names[path] || folder
         }, MapSet.put(slugs, slug)}
      end)

    boards
  end

  defp companion_names(paths) do
    ids =
      for path <- paths,
          {:ok, id} <- [Ecto.UUID.cast(Path.basename(path))],
          path == Links.companion(id),
          do: id

    if ids == [],
      do: %{},
      else:
        Map.new(
          Repo.all(from p in Project, where: p.id in ^ids, select: {p.id, p.name}),
          fn {id, name} -> {Links.companion(id), name} end
        )
  end

  defp available_slug(base, slugs) do
    Stream.iterate(1, &(&1 + 1))
    |> Stream.map(fn
      1 -> base
      n -> "#{base}-#{n}"
    end)
    |> Enum.find(&(not MapSet.member?(slugs, &1)))
  end

  @doc "The domain of a board. An unknown board defaults to personal."
  def domain(path) do
    path = Path.expand(path)
    Enum.find_value(entries(), :personal, &(&1.path == path && &1.domain))
  end

  @doc "Checks whether the path's repository has a local beadwork branch."
  def check_board("/" <> _ = path) do
    case head_sha(Path.expand(path)) do
      {:ok, _sha} -> :ok
      :missing -> no_board(path, "there is no such folder")
      {:error, reason} -> no_board(path, reason)
    end
  end

  def check_board(path) when is_binary(path), do: no_board(path, "a board is an absolute path")
  def check_board(path), do: no_board(inspect(path), "a board is an absolute path")

  @doc "Reads the local beadwork branch SHA, including packed refs and linked worktrees."
  def head_sha(path) do
    with {:ok, :directory} <- type(path),
         {:ok, common} <- git_common_dir(path),
         {:ok, sha} <- Ontic.Git.Refs.beadwork(common) do
      {:ok, sha}
    else
      {:ok, _type} -> :missing
      :no_git -> {:error, "it is not a git repository"}
      :no_branch -> {:error, "its repository has no beadwork branch"}
      {:error, {read, why}} -> {:error, "could not read #{read}: #{Disk.format_error(why)}"}
    end
  end

  defp no_board(path, why), do: {:error, "No bw board at #{path}: #{why}."}

  def git_common_dir(path) do
    with {:ok, git} <- git_dir(Path.expand(path)), do: common_dir(git)
  end

  # The repository's git dir, found as git finds it: the nearest `.git` at
  # or above `dir`, a directory or a file naming one (a worktree or a
  # submodule).
  defp git_dir(dir) do
    dot = Path.join(dir, ".git")
    parent = Path.dirname(dir)

    case type(dot) do
      {:ok, :directory} -> {:ok, dot}
      {:ok, :regular} -> linked_git_dir(dot, dir)
      {:ok, _none} when parent != dir -> git_dir(parent)
      {:ok, _none} -> :no_git
      {:error, _} = error -> error
    end
  end

  defp linked_git_dir(dot, dir) do
    case contents(dot) do
      {:ok, "gitdir:" <> rest} -> {:ok, Path.expand(String.trim(rest), dir)}
      {:ok, _other} -> :no_git
      {:error, _} = error -> error
    end
  end

  # A worktree's git dir names the main one, which holds the branches.
  defp common_dir(git) do
    case contents(Path.join(git, "commondir")) do
      {:ok, :none} -> {:ok, git}
      {:ok, common} -> {:ok, Path.expand(String.trim(common), git)}
      {:error, _} = error -> error
    end
  end

  # One look through Ontic.Ops.Disk, past the VM's file server: what is at
  # `path` (`:none` when nothing is), or the read error with its path.
  defp type(path), do: path |> Disk.stat() |> look(path, & &1.type)
  defp contents(path), do: path |> Disk.read() |> look(path, & &1)

  defp look({:ok, found}, _path, pick), do: {:ok, pick.(found)}

  defp look({:error, why}, _path, _pick) when why in [:enoent, :enotdir, :eisdir],
    do: {:ok, :none}

  defp look({:error, why}, path, _pick), do: {:error, {path, why}}
end
