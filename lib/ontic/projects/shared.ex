defmodule Ontic.Projects.Shared do
  @moduledoc """
  Whether a machine whose link serves one domain may see a project of the other one, and what
  belongs to it (ontic.access.req.shared_project).

  The owner opens such a project with its autonomy key `linked_messages`. Everything that a link
  reads or writes asks here: the snapshot, the routes and their streams, the lists for agents and
  the messages. What nobody opened is closed, and so is what has no project.

  A thing belongs to more than one project when it moved, or when its agent has another project or
  leads one. Then every one of them outside the link's domain has to be opened, so a thread that
  came from a closed project stays closed, with its title and all it says. The database keeps
  each project that a thread, an agent or a worker leaves (`former_projects`), and one that is
  gone counts as closed. It keeps who led a project too: the own chat of an agent that led a
  closed one stays closed, and its threads are judged by themselves. A thread that holds a conversation from another machine or from the disk
  is closed too, since nothing here tells which project that was in.

  Ontic's general agent (`Ontic.Threads.plain_slug/0`) is of no project, and any project can be
  led by a thread of it. So its threads are judged by themselves, and its own chat stays closed.
  """
  import Ecto.Query, only: [dynamic: 2, from: 2]

  alias Ontic.Agents.Agent
  alias Ontic.{Autonomy, Bw, Paths, Repo, Threads}
  alias Ontic.Ops.Disk
  alias Ontic.Projects.{BoardLinks, Project}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Workers.{Tickets, Worker}

  @enforce_keys [:projects, :closed, :strange, :left, :led]
  defstruct @enforce_keys

  @typedoc """
  What one link may see of the other domain: the opened projects by id, the ids of the closed
  ones, those of the agents that belong to a closed one, did so once or lead it, those of
  everything that was in a closed one before, and those of the agents that led one.
  """
  @type t :: %__MODULE__{
          projects: %{String.t() => Project.t()},
          closed: [String.t()],
          strange: [String.t()],
          left: [String.t()],
          led: [String.t()]
        }

  @type kind :: :project | :agent | :thread | :worker | :session

  @doc "What a link for `only` may see of the other domain. A link with both, nil, needs none of it."
  @spec with_link(:work | :personal | nil) :: t()
  def with_link(nil), do: %__MODULE__{projects: %{}, closed: [], strange: [], left: [], led: []}

  def with_link(only) do
    {opened, closed} = others(only)

    if opened == [] do
      with_link(nil)
    else
      ids = Enum.map(closed, & &1.id)
      leads = for %{lead_agent_id: "" <> _ = id} <- closed, do: id
      theirs = Repo.all(from a in Agent, where: a.project_id in ^ids, select: a.id)
      {led, left} = only |> before(Enum.map(opened, & &1.id)) |> Enum.split_with(&elem(&1, 1))
      left = for {id, _led} <- left, do: id

      %__MODULE__{
        projects: Map.new(opened, &{&1.id, &1}),
        closed: ids,
        strange: Enum.uniq((leads ++ left) -- general()) ++ theirs,
        left: left,
        led: for({id, _led} <- led, do: id)
      }
    end
  end

  # The projects of the other domain that the owner opened, and those that stay closed.
  defp others(only) do
    from(p in Project, where: p.domain != ^only)
    |> Repo.all()
    |> Enum.split_with(&Autonomy.linked_messages?/1)
  end

  # What was in a project that is neither of the link's domain nor opened, or led one.
  defp before(only, opened) do
    Repo.all(
      from f in "former_projects",
        left_join: p in Project,
        on: p.id == f.project_id,
        where: is_nil(p.id) or (p.domain != ^only and p.id not in ^opened),
        distinct: true,
        select: {type(f.thing_id, Ecto.UUID), type(f.led, :boolean)}
    )
  end

  defp general do
    Repo.all(
      from a in Agent,
        where: a.slug == ^Threads.plain_slug() and is_nil(a.project_id),
        select: a.id
    )
  end

  @doc "Whether `shared` holds the thing `id`: a worker goes by its ticket, the others by their id."
  @spec open?(t(), kind(), String.t() | nil) :: boolean()
  def open?(_shared, _kind, nil), do: false
  def open?(shared, kind, id), do: id in open(shared, kind, [id])

  @doc "Those of `ids` that `shared` holds."
  @spec open(t(), kind(), [String.t()]) :: MapSet.t(String.t())
  def open(%__MODULE__{projects: none}, _kind, _ids) when none == %{}, do: MapSet.new()
  def open(shared, kind, ids), do: shared |> holds(kind, Enum.uniq(ids)) |> MapSet.new()

  @doc """
  Those of the agents `ids` whose own project a link for `only` may not see. Such an agent can run
  a thread of a project that the link does see, and there its name is left out.
  """
  @spec unnamed(:work | :personal | nil, [String.t()]) :: MapSet.t(String.t())
  def unnamed(nil, _ids), do: MapSet.new()

  def unnamed(only, ids) do
    rows =
      Repo.all(
        from a in Agent,
          join: p in Project,
          on: p.id == a.project_id,
          where: a.id in ^Enum.uniq(ids) and p.domain != ^only,
          select: {a.id, p}
      )

    for {id, project} <- rows, not Autonomy.linked_messages?(project), into: MapSet.new(), do: id
  end

  @doc """
  Whether `path` lies in a project that a link for `only` may not see, or in the attachments of
  a chat of the other domain. A project's are its own folders and those its sessions and workers
  ran in, and the innermost folder decides, so a shared checkout inside a closed folder is open.
  A folder that both kinds used is no sign of a closed one, and neither is one that holds the
  home folder.
  """
  @spec closed_path?(:work | :personal, Path.t()) :: boolean()
  def closed_path?(only, path) do
    other = if only == :work, do: "personal", else: "work"

    if inside?(path, real([Path.join([Paths.state_dir(), "attachments", other])])) do
      true
    else
      {closed, open} =
        Project
        |> Repo.all()
        |> Enum.split_with(&(&1.domain != only and not Autonomy.linked_messages?(&1)))

      open = folders(open)
      closed = (folders(closed) ++ boards(only, closed)) -- open
      deepest(path, real(closed)) > deepest(path, real(open))
    end
  end

  defp folders(projects) do
    ids = Enum.map(projects, & &1.id)

    own =
      for project <- projects,
          folder <- [
            project.workdir,
            Paths.workdir(project.slug),
            Paths.uploads_dir(project.slug),
            Paths.archive_dir(project.slug)
          ],
          do: folder

    ran =
      Repo.all(
        from s in Session,
          where: s.project_id in ^ids,
          distinct: true,
          select: [s.cwd, s.worktree]
      )

    worked =
      Repo.all(from w in Worker, where: w.project_id in ^ids, distinct: true, select: w.worktree)

    home = Path.expand(Paths.home())

    for "/" <> _ = folder <- Enum.uniq(own ++ List.flatten(ran) ++ worked),
        folder = Path.expand(folder),
        folder != home and not inside?(home, [folder]),
        uniq: true,
        do: folder
  end

  # A board of no project is of no opened one.
  defp boards(only, closed) do
    ids = Enum.map(closed, & &1.id)

    for %{path: path, domain: domain} <- Bw.Boards.entries(),
        domain != only,
        of_none_or?(Tickets.board_project(path), ids),
        do: path
  end

  defp of_none_or?(nil, _ids), do: true
  defp of_none_or?(project, ids), do: project.id in ids

  # As written and as they really lie.
  defp real(folders) do
    Enum.flat_map(folders, fn folder ->
      case Disk.realpath(folder) do
        {:ok, real} -> Enum.uniq([folder, real])
        _unreadable -> [folder]
      end
    end)
  end

  defp deepest(path, folders) do
    folders
    |> Enum.filter(&inside?(path, [&1]))
    |> Enum.map(&length(Path.split(&1)))
    |> Enum.max(fn -> 0 end)
  end

  defp inside?(path, folders),
    do: Enum.any?(folders, &(path == &1 or String.starts_with?(path, &1 <> "/")))

  @doc """
  The ticket boards that a link for `only` may see of each opened project, by the project's id. One
  of the other domain that a closed project has too, or whose workers go to one, stays closed.
  """
  @spec boards(:work | :personal) :: %{String.t() => [BoardLinks.board()]}
  def boards(only) do
    {opened, closed} = others(only)
    ids = Enum.map(closed, & &1.id)

    # The closed ones are read only when there is a board to ask about.
    with [_ | _] = found <-
           for(
             {project, boards} <- Enum.zip(opened, BoardLinks.for_projects(opened)),
             board <- boards,
             do: {project.id, board}
           ) do
      theirs =
        for boards <- BoardLinks.for_projects(closed), board <- boards, into: MapSet.new() do
          board.path
        end

      for {id, %{path: path} = board} <- found,
          board.domain == only or (path not in theirs and not closed_board?(path, ids)),
          reduce: %{} do
        by_project -> Map.update(by_project, id, [board], &(&1 ++ [board]))
      end
    else
      [] -> %{}
    end
  end

  @doc "The paths of the boards that `boards/1` gives."
  @spec board_paths(:work | :personal) :: [Path.t()]
  def board_paths(only),
    do: for({_project, boards} <- boards(only), %{path: path} <- boards, uniq: true, do: path)

  defp closed_board?(path, closed) do
    project = Tickets.board_project(path)
    project != nil and project.id in closed
  end

  @doc "The conversation that leads the opened `project`, or nil when it is also of a closed one."
  @spec lead(t(), Project.t()) :: Ontic.Projects.Lead.chat() | nil
  def lead(shared, project) do
    # A lead thread with no title goes by the name of the lead agent.
    with false <- project.lead_agent_id in shared.strange,
         %{target: {kind, id}} = chat <- Ontic.Projects.Lead.chat(project),
         true <- open?(shared, kind, id),
         do: chat,
         else: (_closed_or_none -> nil)
  end

  defp holds(shared, :project, ids), do: Enum.filter(ids, &is_map_key(shared.projects, &1))

  # Its own chat holds the sessions it ran in each project it had.
  defp holds(shared, :agent, ids) do
    past =
      from s in Session,
        where: s.agent_id in ^ids and is_nil(s.thread_id) and s.kind == :chat,
        where: s.project_id in ^shared.closed,
        select: s.agent_id

    Repo.all(
      from a in Agent,
        where: a.id in ^ids and a.id not in ^shared.strange and a.id not in ^shared.led,
        where: a.project_id in ^Map.keys(shared.projects),
        select: a.id
    ) -- Repo.all(past)
  end

  defp holds(shared, :thread, ids) do
    past =
      from s in Session, where: s.thread_id in ^ids, where: ^closed(shared), select: s.thread_id

    Repo.all(
      from t in Thread,
        where: t.id in ^ids and t.id not in ^shared.left,
        where: t.project_id in ^Map.keys(shared.projects),
        where: is_nil(t.agent_id) or t.agent_id not in ^shared.strange,
        select: t.id
    ) -- Enum.uniq(Repo.all(past))
  end

  defp holds(shared, :worker, refs) do
    past =
      from s in Session,
        where: s.kind == :worker and s.ticket_ref in ^refs,
        where: ^closed(shared),
        select: s.ticket_ref

    Repo.all(
      from w in Worker,
        where: w.ticket_ref in ^refs and w.id not in ^shared.left,
        where: w.project_id in ^Map.keys(shared.projects),
        select: w.ticket_ref
    ) -- Enum.uniq(Repo.all(past))
  end

  # A session is open with the thread, the worker or the chat it is of, a helper's with the one
  # that asked for it. Whatever they are of is read together, however many they are.
  defp holds(shared, :session, ids) do
    sessions = with_askers(ids)
    places = for {_id, session} <- sessions, {_kind, _id} = place <- [place(session)], do: place

    open =
      for {kind, places} <- Enum.group_by(places, &elem(&1, 0), &elem(&1, 1)),
          kind != :session,
          into: %{},
          do: {kind, open(shared, kind, places)}

    Enum.filter(ids, &holds?(shared, sessions, open, &1))
  end

  defp holds?(shared, sessions, open, id) do
    # Each is asked once on the way up, so a line that leads back to itself ends.
    case Map.pop(sessions, id) do
      {nil, _sessions} ->
        false

      {session, sessions} ->
        session.project_id not in shared.closed and session.agent_id not in shared.strange and
          case place(session) do
            {:session, asker} -> holds?(shared, sessions, open, asker)
            {kind, place} -> place in open[kind]
            nil -> false
          end
    end
  end

  # Those sessions and the ones that asked for them, up to the first that nobody asked for.
  defp with_askers(ids, known \\ %{})
  defp with_askers([], known), do: known

  defp with_askers(ids, known) do
    found = Repo.all(from s in Session, where: s.id in ^ids)
    known = Enum.into(found, known, &{&1.id, &1})

    askers =
      for session <- found,
          {:session, id} <- [place(session)],
          not is_map_key(known, id),
          uniq: true,
          do: id

    with_askers(askers, known)
  end

  defp place(%Session{kind: kind, parent_session_id: "" <> _ = id})
       when kind in [:helper, :side_chat],
       do: {:session, id}

  defp place(%Session{thread_id: "" <> _ = id}), do: {:thread, id}
  defp place(%Session{kind: :worker, ticket_ref: "" <> _ = ref}), do: {:worker, ref}

  defp place(%Session{kind: :chat, agent_id: "" <> _ = id, project_id: "" <> _}),
    do: {:agent, id}

  defp place(_session), do: nil

  # Where a conversation from another machine or from the disk was before, nothing here tells.
  defp closed(shared) do
    dynamic(
      [s],
      s.project_id in ^shared.closed or s.agent_id in ^shared.strange or
        s.source == "external" or not is_nil(json_extract_path(s.pointer, ["from"]))
    )
  end
end
