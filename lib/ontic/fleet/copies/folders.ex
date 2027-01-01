defmodule Ontic.Fleet.Copies.Folders do
  @moduledoc """
  The folders on this temporary machine where agents keep files of their own, in Ontic's state
  folder (ontic.platform.copy_folders): those of threads, helpers and projects, a project's uploads,
  archive and own ticket board, and the one for agents without a project. They are named with
  their size before the machine ends, and copied only when the owner says so (`pick!/1`, then
  `Ontic.Fleet.Copies.FolderArchives`). One that is empty, or whose files all went as artifacts,
  is left out.

  Two things in them do not count as files of the agents, and the owner reads that:

    * what a program makes again from the rest, such as `node_modules`
    * a checkout of a repo with a remote, which `Ontic.Fleet.Copies.Commits` looks at as Git
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{FolderArchives, Inventory, Preparing}
  alias Ontic.{Paths, Repo}
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread

  @roots ~w(threads helpers projects uploads archive boards)
  @own "chief"

  @made ~w(node_modules _build .venv venv __pycache__ .elixir_ls .mypy_cache .pytest_cache)
  # These can be anything unless the file beside them says what they are of.
  @made_beside %{"deps" => "mix.exs", "target" => "Cargo.toml"}

  @type walk :: %{
          files: [{Path.t(), non_neg_integer(), integer()}],
          made: non_neg_integer(),
          clones: [Path.t()],
          alone: [Path.t()],
          closed: non_neg_integer()
        }
  @type item :: %{
          kind: :folder | :folder_name,
          repo: String.t(),
          name: Path.t(),
          title: String.t() | nil,
          commit: nil,
          bytes: non_neg_integer(),
          made: non_neg_integer(),
          clones: non_neg_integer()
        }

  @doc "All of them."
  @spec all() :: [Path.t()]
  def all do
    inside =
      for root <- @roots,
          dir = Path.join(Paths.state_dir(), root),
          name <- names(dir),
          do: Path.join(dir, name)

    for folder <- inside ++ [Path.join(Paths.state_dir(), @own)],
        match?({:ok, %File.Stat{type: :directory}}, File.lstat(folder)),
        do: folder
  end

  @doc """
  Each that is not picked, without those whose files are all among `copied`. One whose name no key
  can hold is a `folder_name`, since it cannot be picked.
  """
  @spec look([Inventory.item()]) :: [item()]
  def look(copied) do
    copied = for %{path: "/" <> _ = path, stamp: _} <- copied, into: MapSet.new(), do: path

    for folder <- all() -- picked(),
        walk = walk(folder),
        walk.closed > 0 or Enum.any?(walk.files, fn {path, _size, _at} -> path not in copied end) do
      %{
        kind: if(FolderArchives.fits?(folder), do: :folder, else: :folder_name),
        repo: "agents",
        name: folder,
        title: owner(folder).title,
        commit: nil,
        bytes: bytes(walk),
        made: walk.made,
        clones: length(walk.clones)
      }
    end
  end

  @doc "The checkouts with a remote in all of them."
  @spec clones() :: [Path.t()]
  def clones, do: Enum.flat_map(all(), &walk(&1).clones)

  @doc """
  Whose `folder` is: the title of the thread, of the helper's session or of the project, and the
  domain. Both are nil when nothing here says so.
  """
  @spec owner(Path.t()) :: %{title: String.t() | nil, domain: :work | :personal | nil}
  def owner(folder) do
    root = folder |> Path.dirname() |> Path.basename()
    {slug, id} = parts(Path.basename(folder))

    row =
      case root do
        "threads" ->
          id &&
            Repo.one(
              from t in Thread, where: t.id == ^id, select: {t.title, t.domain, t.project_id}
            )

        "helpers" ->
          id &&
            Repo.one(
              from s in Session, where: s.id == ^id, select: {s.title, s.domain, s.project_id}
            )

        _project ->
          nil
      end

    {title, domain, project_id} = row || {nil, nil, nil}

    project =
      project(project_id, if(root == "boards", do: nil, else: slug), root == "boards" && slug)

    %{
      title:
        if(root in ["threads", "helpers"],
          do: title && Thread.display_title(title),
          else: project && project.name
        ),
      domain: (project && project.domain) || domain
    }
  end

  defp parts(name) do
    with [slug, id] <- String.split(name, "--", parts: 2),
         {:ok, id} <- Ecto.UUID.cast(id),
         do: {slug, id},
         else: (_no_id -> {name, nil})
  end

  # A board stands under the id of its project, and the others under its folder's name.
  defp project(nil, nil, id) do
    with {:ok, id} <- Ecto.UUID.cast(id), do: Repo.get(Project, id), else: (:error -> nil)
  end

  defp project(nil, folder, _board) do
    Repo.one(
      from p in Project,
        where: p.folder == ^folder or (is_nil(p.folder) and p.slug == ^folder),
        limit: 1
    )
  end

  defp project(id, _folder, _board), do: Repo.get(Project, id)

  @doc "How many bytes the files of `walk` are."
  @spec bytes(walk()) :: non_neg_integer()
  def bytes(walk), do: walk.files |> Enum.map(&elem(&1, 1)) |> Enum.sum()

  @doc """
  The files in `folder`, each with its size and when it was written, in the order of their paths.
  A link counts as itself and is not followed. `closed` is how many folders in it cannot be read,
  and `alone` the checkouts without a remote, whose files are all among them.
  """
  @spec walk(Path.t()) :: walk()
  def walk(folder) do
    none = %{files: [], made: 0, clones: [], alone: [], closed: 0}
    walk = checkout(folder, none)
    %{walk | files: Enum.sort(walk.files)}
  end

  defp walk(dir, walk) do
    {names, walk} =
      case list(dir) do
        {:ok, names} -> {names, walk}
        {:error, :enoent} -> {[], walk}
        {:error, _closed} -> {[], %{walk | closed: walk.closed + 1}}
      end

    Enum.reduce(names, walk, fn name, walk ->
      path = Path.join(dir, name)

      case :file.read_link_info(path, [:raw, time: :posix]) do
        {:ok, info} ->
          case File.Stat.from_record(info) do
            %File.Stat{type: :directory} -> inside(path, name, names, walk)
            stat -> %{walk | files: [{path, size(stat), stat.mtime} | walk.files]}
          end

        {:error, _gone} ->
          walk
      end
    end)
  end

  defp inside(path, name, beside, walk) do
    cond do
      name in @made or @made_beside[name] in beside -> %{walk | made: walk.made + 1}
      true -> checkout(path, walk)
    end
  end

  # Without a remote nothing could take its commits, so it goes as plain files.
  defp checkout(path, walk) do
    case git(path) do
      :clone -> %{walk | clones: [path | walk.clones]}
      :alone -> walk(path, %{walk | alone: [path | walk.alone]})
      nil -> walk(path, walk)
    end
  end

  defp git(path) do
    git = Path.join(path, ".git")

    case File.lstat(git) do
      {:ok, %File.Stat{type: :directory}} ->
        if remote?(Path.join(git, "config")), do: :clone, else: :alone

      # A worktree of a checkout elsewhere.
      {:ok, %File.Stat{type: :regular}} ->
        :clone

      _none ->
        nil
    end
  end

  defp remote?(config) do
    case File.read(config) do
      {:ok, text} -> String.contains?(text, "[remote ")
      {:error, _none} -> false
    end
  end

  defp size(%File.Stat{type: :regular, size: size}), do: size
  defp size(_link_or_other), do: 0

  defp names(dir), do: with({:error, _none} <- list(dir), do: {:ok, []}) |> elem(1)

  # Also a name that is no text, which `File.ls/1` leaves out.
  defp list(dir) do
    with {:ok, names} <- :file.list_dir_all(dir),
         do:
           {:ok,
            names |> Enum.map(&if(is_list(&1), do: List.to_string(&1), else: &1)) |> Enum.sort()}
  end

  ## What the owner picked

  @doc "Keeps that `folders` are copied too, as far as there are such and a key can hold the name."
  @spec pick!([Path.t()]) :: :ok
  def pick!(folders) do
    new = Enum.filter(all(), &(&1 in folders and FolderArchives.fits?(&1)))
    picked = Enum.uniq(picked() ++ new)
    File.write!(path(), Jason.encode!(picked))
  end

  @doc "The folders the owner picked. None while the machine is not prepared."
  @spec picked() :: [Path.t()]
  def picked do
    with true <- Preparing.on?(),
         {:ok, text} <- File.read(path()),
         {:ok, [_ | _] = folders} <- Jason.decode(text),
         do: folders,
         else: (_none -> [])
  end

  @doc "The checkouts without a remote in the folders that are picked. They go with all their files."
  @spec alone() :: MapSet.t(Path.t())
  def alone, do: picked() |> Enum.flat_map(&walk(&1).alone) |> MapSet.new()

  @doc "Forgets what was picked."
  @spec clear() :: :ok
  def clear do
    File.rm(path())
    :ok
  end

  defp path, do: Path.join(Paths.state_dir(), "folders-to-copy")
end
