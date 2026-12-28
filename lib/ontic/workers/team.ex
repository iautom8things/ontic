defmodule Ontic.Workers.Team do
  @moduledoc """
  Who started a worker and which workers of the same starter run beside it
  (ontic.workers.team), each by a name that takes messages on the machine that
  reads it: bare here, `machine/ref` for one on a linked machine.

  The list comes from `workers.started_by_session_id`, or `started_by_remote` when
  the starter sits on a linked machine, and from the starts this machine follows on
  linked ones (`Ontic.Fleet.RemoteNotify`). A machine that runs a worker for a
  linked starter does not know that starter's workers elsewhere, so the start
  carries their names (`names_for/2`), and the row keeps them with the starter.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [json_text: 2]

  alias Ontic.{Agents, Repo, Runtime}
  alias Ontic.Fleet.{RemoteNotify, Store}
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Worker

  @type mate :: %{
          name: String.t(),
          queued?: boolean(),
          idle?: boolean(),
          domain: :work | :personal | nil
        }

  @most 20
  @ref ~r/\A[A-Za-z0-9][A-Za-z0-9._-]{0,99}\z/
  @machine ~r/\A[a-z0-9][a-z0-9-]*\z/
  @waiting [:queued, :starting]

  @doc """
  The workers that the sessions `ids` started and that still wait or run, here and
  on linked machines, without the one on `except`. `states` are those of a linked
  worker whose round is over and that still counts, such as `"idle"`.
  """
  @spec of([String.t()], String.t() | nil, [String.t()]) :: [mate()]
  def of(ids, except \\ nil, states \\ []) do
    here =
      from w in Worker,
        where: w.started_by_session_id in ^ids and w.status in [:queued, :starting, :started]

    going(here, except) ++ linked(ids, states)
  end

  defp going(query, except) do
    Repo.all(
      from w in query,
        left_join: p in Project,
        on: p.id == w.project_id,
        left_join: s in Session,
        on: s.id == w.session_id,
        order_by: [asc: w.inserted_at],
        select: {w.ticket_ref, w.status, s.status, p.domain, w.domain}
    )
    |> Enum.filter(fn {ref, status, _session, _project, _own} ->
      ref != except and (status in @waiting or Runtime.live?({:worker, ref}))
    end)
    |> Enum.map(fn {ref, status, session, project, own} ->
      %{
        name: ref,
        queued?: status == :queued,
        idle?: status == :started and session == :idle,
        domain: project || own
      }
    end)
  end

  # What a worker on a linked machine is about is known from that machine's list.
  # The key of a work start reaches only work. `states` are those of a round that is over
  # in which one still counts. A start with no answer yet has no sure name, and it can be the
  # one that asks.
  defp linked(ids, states) do
    rows =
      Repo.all(
        from w in RemoteNotify,
          where: w.starter_session_id in ^ids,
          where: is_nil(w.start_id) or not is_nil(w.answered_at),
          where: w.status == :active or (w.status == :notified and w.last_state in ^states),
          order_by: [asc: w.inserted_at],
          select: {w.peer, w.ticket_ref, w.domain, w.status}
      )

    # A worker started twice has two rows, and one that still runs comes first.
    rows =
      rows
      |> Enum.sort_by(&(elem(&1, 3) == :notified))
      |> Enum.uniq_by(&Tuple.delete_at(&1, 3))

    for {peer, ref, key, status} <- rows do
      domain = there(peer, ref) || if(key == :work, do: :work)
      %{name: "#{peer}/#{ref}", queued?: false, idle?: status == :notified, domain: domain}
    end
  end

  defp there(peer, ref) do
    workers = get_in(Store.get(peer) || %{}, [Access.key(:snapshot, nil), "workers"])

    case Enum.find(List.wrap(workers), &(&1["ref"] == ref)) do
      %{"domain" => domain} when domain in ["work", "personal"] ->
        String.to_existing_atom(domain)

      _unknown ->
        nil
    end
  end

  @doc """
  The names that go with a start by `session` on a linked machine in `domain`: its
  workers on this machine and on other linked ones, as that one calls them. A name on a
  third machine has this one in front, which passes a message on (ontic.tools.passed_on).
  """
  @spec names_for(Session.t(), :work | :personal) :: [String.t()]
  def names_for(%Session{id: id}, domain) do
    here = Ontic.Instances.name()

    names =
      from(w in Worker,
        where: w.started_by_session_id == ^id and w.status in [:queued, :starting, :started]
      )
      |> going(nil)
      |> Kernel.++(linked([id], ["idle"]))
      |> Enum.filter(&(&1.domain == domain))
      |> Enum.map(&"#{here}/#{&1.name}")

    Enum.take(names, @most)
  end

  @doc """
  The starter on a linked machine as the row keeps it, with the names that came with
  its start. They go into an agent's first message, so only names of that machine's
  own workers stay.
  """
  @spec with_names(map() | nil, term()) :: map() | nil
  def with_names(%{"peer" => peer} = starter, names) when is_list(names) do
    kept =
      for name <- Enum.take(names, @most),
          is_binary(name),
          name = near(String.split(name, "/"), peer),
          do: name

    if kept == [], do: starter, else: Map.put(starter, "team", kept)
  end

  def with_names(starter, _names), do: starter

  # The name of a worker as this machine reaches it, or nil for one that it lists itself.
  defp near([peer, ref], peer), do: if(Regex.match?(@ref, ref), do: "#{peer}/#{ref}")

  defp near([peer, machine, ref], peer) do
    cond do
      not (Regex.match?(@ref, ref) and Regex.match?(@machine, machine)) -> nil
      machine == Ontic.Instances.name() -> nil
      Ontic.Messages.linked?(machine) -> "#{machine}/#{ref}"
      true -> "#{peer}/#{machine}/#{ref}"
    end
  end

  defp near(_other, _peer), do: nil

  @doc """
  What a worker's first message says of its team, or "" for one that the owner
  started. A worker reads nothing of the other domain, not even a name.
  """
  @spec intro(Worker.t()) :: String.t()
  # copy: agent
  def intro(%Worker{} = worker), do: Ontic.Swarms.intro(worker) || starter_intro(worker)

  # copy: agent
  defp starter_intro(worker) do
    domain = domain(worker)

    case starter(worker, domain) do
      nil ->
        ""

      {who, name, mates} ->
        beside =
          for %{name: mate, domain: ^domain} <- mates, uniq: true, do: mate

        "#{who} started you and goes by #{name}. " <>
          beside(Enum.take(beside, @most)) <>
          "Write with messages_send, and only when you need something: no thanks and no status notes. "
    end
  end

  defp beside([]), do: ""
  defp beside(names), do: "Beside you work #{Enum.join(names, ", ")}. "

  defp domain(%Worker{project_id: id} = worker) do
    project = id && Repo.get(Project, id)
    (project && project.domain) || worker.domain || :work
  end

  defp starter(%Worker{started_by_remote: %{"peer" => peer, "session_id" => id} = by} = w, domain)
       when is_binary(id) and id != "" do
    here =
      from w in Worker,
        where: json_text(w.started_by_remote, "peer") == ^peer,
        where: json_text(w.started_by_remote, "session_id") == ^id,
        where: w.status in [:queued, :starting, :started]

    # The key it came with says what may be known of the starter and its workers there.
    from = if by["domain"] == "work", do: :work, else: :personal
    there = for name <- List.wrap(by["team"]), do: %{name: name, domain: from}
    known? = domain == :personal or from == :work
    who = if known?, do: "#{by["agent"]} on #{peer}", else: "An agent on #{peer}"
    {who, "#{peer}/#{id}", there ++ going(here, w.ticket_ref)}
  end

  defp starter(%Worker{started_by_session_id: id} = worker, domain) when is_binary(id) do
    with %Session{} = session <- Repo.get(Session, id) do
      agent = Agents.get(session.agent_id)
      known? = domain == :personal or Ontic.Messages.session_domain(session) == :work
      who = if known? and agent, do: agent.name, else: "The agent that gave you this work"
      {who, name(session, agent), of([id], worker.ticket_ref)}
    end
  end

  defp starter(_worker, _domain), do: nil

  # A name that still finds the starter when its session was replaced.
  defp name(%Session{kind: :worker, ticket_ref: ref}, _agent) when is_binary(ref), do: ref
  defp name(%Session{kind: :chat, thread_id: id}, _agent) when is_binary(id), do: id
  defp name(%Session{kind: :chat}, %{slug: slug}) when is_binary(slug), do: slug
  defp name(session, _agent), do: session.id
end
