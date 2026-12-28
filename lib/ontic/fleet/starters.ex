defmodule Ontic.Fleet.Starters do
  @moduledoc """
  Which conversation started each worker on a linked machine
  (ontic.web.shell.req.rail_tree). That machine often does not know, but this one keeps
  every start it sends (`Ontic.Fleet.RemoteNotify`) and every member of a swarm
  (`Ontic.Swarms.Member`), also after the worker's round is over.

  When both the starter and the worker are on linked machines, only the worker's machine
  knows: a start brings the key of its conversation (`conversation/2`), and the snapshot's
  worker row names it. `among/1` finds that conversation in the lists of the other machines.
  """
  import Ecto.Query

  alias Ontic.Repo
  alias Ontic.Fleet.RemoteNotify
  alias Ontic.Sessions.Session
  alias Ontic.Swarms.Member
  alias OnticWeb.Peer.Scope

  # Nothing of such a start runs there, so what has its ref is somebody else's.
  @gone ~w(lost replaced)

  @doc """
  The keys of who started the workers `{machine, ref}`, as `OnticWeb.RailTree` names
  rows: `thread:<id>`, `chat:<agent id>` or `worker:<ref>`, with `<machine>:` before it when
  that one is on a linked machine. The newest start counts. No workers, no query.
  """
  @spec of([{String.t(), String.t()}]) :: %{{String.t(), String.t()} => String.t()}
  def of([]), do: %{}

  def of(workers) do
    {machines, refs} = Enum.unzip(workers)
    machines = Enum.uniq(machines)
    refs = Enum.uniq(refs)

    {started, coordinated} =
      Repo.read_many([fn -> started(machines, refs) end, fn -> coordinated(machines, refs) end])

    started |> Map.merge(coordinated) |> Map.take(workers)
  end

  @doc """
  The conversation that `session` belongs to, as `of/1` names it, for a start under the key
  of `domain`. What goes under a work key names only a conversation that sits in work, by
  the rule that also says which rows a link for work alone lists.
  """
  @spec conversation(Session.t(), :work | :personal) :: String.t() | nil
  def conversation(%Session{} = session, domain) do
    if domain == :personal or Scope.session_domain(session) == :work do
      ref = if session.kind == :worker, do: session.ticket_ref
      key(:worker, ref) || key(:thread, session.thread_id) || key(:agent, session.agent_id)
    end
  end

  @uuid "[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}"

  @doc "A conversation's key as another machine sent it, or nil when it is none."
  @spec cast(term()) :: String.t() | nil
  def cast(key) when is_binary(key) do
    if key =~ ~r/\A((thread|chat):#{@uuid}|worker:[A-Za-z0-9][A-Za-z0-9._-]{0,99})\z/, do: key
  end

  def cast(_none), do: nil

  @doc """
  The rows that the workers among `agents` (`Ontic.Fleet.Remote.agents/1`) stand under by
  what their own machines say, as `of/1` answers. Machines name each other differently, so
  the conversation's id decides, or the session's for a start that brought no conversation.
  The machine's name decides only between two that have the same id. A conversation that no
  linked machine lists can be one of this machine.
  """
  @spec among([map()]) :: %{{String.t(), String.t()} => String.t()}
  def among(agents) do
    named = for %{ref: ref, started_by_remote: %{}} = a when is_binary(ref) <- agents, do: a

    if named == [] do
      %{}
    else
      rows = for %{peer_key: key} = a when is_binary(key) <- agents, do: a
      keys = Enum.group_by(rows, & &1.peer_key)
      sessions = rows |> Enum.filter(& &1.session_id) |> Enum.group_by(& &1.session_id)

      for %{started_by_remote: by} = a <- named,
          found = keys[by.conversation] || sessions[by.session] || [],
          key = row_of(found, by),
          into: %{},
          do: {{a.instance, a.ref}, key}
    end
  end

  defp row_of([], by), do: by.conversation
  defp row_of([row], _by), do: row.instance <> ":" <> row.peer_key

  defp row_of(rows, by) do
    with %{} = row <- Enum.find(rows, &(&1.instance == by.machine)), do: row_of([row], by)
  end

  defp started(machines, refs) do
    rows =
      Repo.all(
        from w in RemoteNotify,
          left_join: s in Session,
          on: s.id == w.starter_session_id and s.kind == :worker,
          where: w.peer in ^machines and w.ticket_ref in ^refs,
          where: is_nil(w.last_state) or w.last_state not in @gone,
          order_by: [asc: w.inserted_at],
          select: {{w.peer, w.ticket_ref}, s.ticket_ref, w.starter_thread_id, w.starter_agent_id}
      )

    for {worker, ref, thread, agent} <- rows,
        key = key(:worker, ref) || key(:thread, thread) || key(:agent, agent),
        into: %{},
        do: {worker, key}
  end

  defp coordinated(machines, refs) do
    rows =
      Repo.all(
        from m in Member,
          join: c in Member,
          on: c.swarm_id == m.swarm_id and c.role == :coordinator,
          where: m.role != :coordinator and m.target_type == :worker,
          where: m.target_id in ^refs and m.peer in ^machines,
          order_by: [asc: m.inserted_at],
          select: {{m.peer, m.target_id}, c.peer, c.target_type, c.target_id}
      )

    for {worker, machine, type, id} <- rows,
        key = key(type, id),
        into: %{},
        do: {worker, if(machine, do: machine <> ":" <> key, else: key)}
  end

  defp key(_type, nil), do: nil
  defp key(:agent, id), do: "chat:" <> id
  defp key(type, id), do: "#{type}:#{id}"
end
