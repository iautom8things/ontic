defmodule Ontic.Fleet.Starters do
  @moduledoc """
  Which conversation started each worker on a linked machine
  (ontic.web.shell.req.rail_tree). That machine often does not know, but this one keeps
  every start it sends (`Ontic.Fleet.RemoteNotify`) and every member of a swarm
  (`Ontic.Swarms.Member`), also after the worker's round is over.
  """
  import Ecto.Query

  alias Ontic.Fleet.RemoteNotify
  alias Ontic.Repo
  alias Ontic.Sessions.Session
  alias Ontic.Swarms.Member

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
