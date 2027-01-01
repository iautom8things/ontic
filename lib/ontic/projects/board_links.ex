defmodule Ontic.Projects.BoardLinks do
  @moduledoc """
  Which bw boards belong to a project (ontic.web.project.req.board_links).

  A project's boards are, in order: the boards the owner linked by hand
  (`Ontic.Projects.BoardLink` rows with no `unlinked_at`), the board in its
  working folder, the boards at its repo's checkouts in the repo catalog,
  and the boards `config :ontic, Ontic.Workers, boards:` names for its
  slug. Only listed boards count, each once, tagged `explicit?` when a link
  row holds it. `Ontic.Workers.Tickets` also reads these rows, to find the repo of a
  ticket whose board lives in a repo of no project (ontic.workers.linked_board_repo).

  A work project never links a personal board, since its agents could not read
  it on a work login; a personal project may link a work board.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Repo, Repos}
  alias Ontic.Bw.{Boards, Store}
  alias Ontic.Ops.Disk
  alias Ontic.Projects.{BoardLink, Project}
  alias Ontic.Workers.Tickets

  @state_keys [:state, :error, :active_error, :syncing?, :dirty?, :counts, :labels, :label_counts]

  @type board :: %{
          required(:path) => Path.t(),
          required(:slug) => String.t(),
          optional(atom()) => term()
        }

  @doc """
  The listed boards of `project`, explicit links first, each tagged
  `explicit?`. A project with no candidate path reads no board list.
  """
  @spec for_project(Project.t()) :: [board()]
  def for_project(%Project{} = project), do: hd(for_projects([project]))

  @doc "`for_project/1` of each of the `projects`, in their order, with one read for all."
  @spec for_projects([Project.t()]) :: [[board()]]
  def for_projects(projects) do
    explicit = explicit_paths(projects)

    paths =
      for project <- projects do
        linked = Map.get(explicit, project.id, [])
        {linked, Enum.uniq(linked ++ detected_paths(project))}
      end

    by_path =
      if Enum.all?(paths, &match?({_linked, []}, &1)),
        do: %{},
        else: Map.new(listed(), &{&1.path, &1})

    for {linked, all} <- paths do
      for path <- all, board = by_path[path], do: Map.put(board, :explicit?, path in linked)
    end
  end

  @doc """
  The bw boards in the project's folder or at its repo's checkout that the
  board list does not hold yet, from the repo catalog's own read, so no
  disk is read here: `%{path, name}` each.
  """
  @spec unlisted_for_project(Project.t()) :: [%{path: Path.t(), name: String.t()}]
  def unlisted_for_project(%Project{} = project) do
    candidates =
      [workdir_entry(project), repo_entry(project)]
      |> Enum.reject(&is_nil/1)
      |> Enum.filter(&(&1[:has_bw_board?] == true))
      |> Enum.map(& &1.path)
      |> Enum.uniq()

    if candidates == [] do
      []
    else
      listed = MapSet.new(listed(), & &1.path)

      for path <- candidates,
          not MapSet.member?(listed, path),
          do: %{path: path, name: Path.basename(path)}
    end
  end

  @doc """
  The listed boards the owner can link to `project`: every board not already
  its own, `allowed?` false with the rule's words as `reason` when the
  domain rule refuses it. A folder that is listed by two paths, one a link to
  the other, comes once and by its real path. `own`, the project's boards when
  the caller has read them already, saves reading them again.
  """
  @spec available_to_link(Project.t(), [board()] | nil) ::
          [%{board: board(), allowed?: boolean(), reason: String.t() | nil}]
  def available_to_link(%Project{} = project, own \\ nil) do
    own = MapSet.new(own || for_project(project), &real_path/1)

    for board <- once(listed()), not MapSet.member?(own, real_path(board)) do
      case refusal(project, board) do
        nil -> %{board: board, allowed?: true, reason: nil}
        reason -> %{board: board, allowed?: false, reason: reason}
      end
    end
  end

  defp once(boards) do
    paths = MapSet.new(boards, & &1.path)

    boards
    |> Enum.reject(fn board ->
      real = real_path(board)
      real != board.path and MapSet.member?(paths, real)
    end)
    |> Enum.uniq_by(&real_path/1)
  end

  # One that cannot be read goes by the path it has.
  defp real_path(%{path: path}) do
    case Disk.realpath(path) do
      {:ok, real} -> real
      {:error, _why} -> path
    end
  end

  @doc """
  Links the listed board at `path` to `project`, or links it again after an
  Unlink. Refuses a board off the list and a personal board on a work
  project.
  """
  @spec link(Project.t(), Path.t(), keyword()) :: {:ok, BoardLink.t()} | {:error, term()}
  def link(%Project{} = project, path, opts \\ []) when is_binary(path) do
    path = Path.expand(path)
    actor = Keyword.get(opts, :by, :owner)

    with {:ok, board} <- listed_board(path),
         :ok <- allowed(project, board) do
      actor
      |> Ledger.transact("Linked the board #{board.name} to #{project.name}", fn _change ->
        lock!(project, path)

        case Repo.get_by(BoardLink, project_id: project.id, board_path: path) do
          nil ->
            %BoardLink{project_id: project.id}
            |> BoardLink.changeset(%{board_path: path})
            |> Repo.insert()

          %BoardLink{unlinked_at: nil} = row ->
            {:ok, row}

          row ->
            row |> BoardLink.changeset(%{unlinked_at: nil}) |> Repo.update()
        end
      end)
      |> unwrap()
    end
  end

  @doc "Unlinks the board at `path` that the owner linked to `project`. The row stays, stamped."
  @spec unlink(Project.t(), Path.t(), keyword()) :: {:ok, BoardLink.t()} | {:error, :not_linked}
  def unlink(%Project{} = project, path, opts \\ []) when is_binary(path) do
    path = Path.expand(path)
    actor = Keyword.get(opts, :by, :owner)

    actor
    |> Ledger.transact(
      "Unlinked the board #{Path.basename(path)} from #{project.name}",
      fn _change ->
        lock!(project, path)

        case Repo.get_by(BoardLink, project_id: project.id, board_path: path) do
          %BoardLink{unlinked_at: nil} = row ->
            row |> BoardLink.changeset(%{unlinked_at: DateTime.utc_now()}) |> Repo.update()

          _none ->
            {:error, :not_linked}
        end
      end
    )
    |> unwrap()
  end

  defp explicit_paths(projects) do
    ids = for %{id: "" <> _ = id} <- projects, do: id

    Repo.all(
      from l in BoardLink,
        where: l.project_id in ^ids and is_nil(l.unlinked_at),
        order_by: [asc: l.inserted_at],
        select: {l.project_id, l.board_path}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  end

  defp detected_paths(%Project{} = project) do
    workdir = if absolute?(project.workdir), do: [Path.expand(project.workdir)], else: []

    repo =
      case repo_entry(project) do
        %{path: path} = entry -> [path | Map.get(entry, :alternate_paths, [])]
        nil -> []
      end

    # The config file may still name the slug the project had first.
    names = [project.slug, Project.folder(project)]

    configured =
      for {path, opts} <- Tickets.board_options(), opts[:project] in names, do: Path.expand(path)

    workdir ++ repo ++ configured
  end

  defp workdir_entry(%Project{workdir: workdir}) do
    if absolute?(workdir) do
      path = Path.expand(workdir)

      case Repos.by_path(path) do
        %{path: ^path} = entry -> entry
        _other -> nil
      end
    end
  end

  defp repo_entry(%Project{repo_key: key}) when is_binary(key) and key != "",
    do: Repos.Catalog.by_key(key)

  defp repo_entry(_project), do: nil

  defp absolute?("/" <> _), do: true
  defp absolute?(_workdir), do: false

  @doc """
  `boards` with each one's load state, labels and counts read again from
  the index (`Ontic.Bw.Store`), so a board that finished loading or failed
  since it was read shows as it is now.
  """
  @spec with_state([board()]) :: [board()]
  def with_state(boards) do
    for board <- boards do
      case Store.board(board.path) do
        nil -> board
        cached -> Map.merge(board, Map.take(cached, @state_keys))
      end
    end
  end

  # The board list as it is now, each board with the index's load state.
  # The list itself (Boards.entries/0) decides which boards there are and
  # their names, domains and Watch on Home, since the index catches up with
  # an Add or a switch only after it has answered. A board only the index
  # holds still counts.
  defp listed do
    cached = Store.boards()
    entries = Boards.entries()
    known = MapSet.new(entries, & &1.path)
    by_path = Map.new(cached, &{&1.path, &1})

    for(entry <- entries, do: Map.merge(Map.take(by_path[entry.path] || %{}, @state_keys), entry)) ++
      Enum.reject(cached, &MapSet.member?(known, &1.path))
  end

  defp listed_board(path) do
    case Enum.find(listed(), &(&1.path == path)) do
      nil -> {:error, :unlisted_board}
      board -> {:ok, board}
    end
  end

  defp refusal(%Project{domain: :work}, %{domain: :personal}),
    do: "A work project cannot link a personal board."

  defp refusal(_project, _board), do: nil

  defp allowed(project, board) do
    case refusal(project, board) do
      nil -> :ok
      reason -> {:error, {:refused, reason}}
    end
  end

  defp lock!(project, path), do: Repo.advisory_lock!("project_board:#{project.id}:#{path}")

  defp unwrap({:ok, {_change, result}}), do: {:ok, result}
  defp unwrap({:error, _reason} = error), do: error
end
