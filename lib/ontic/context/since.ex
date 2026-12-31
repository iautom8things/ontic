defmodule Ontic.Context.Since do
  @moduledoc """
  The since list (ontic.runtime.session.req.since_list): what happened
  between an agent's last visit to a thread (the newest `last_visit_at` on
  the sessions of its canonical chat, or of one project thread) and the
  time it is given. New facts by kind with each kind's count and its
  five newest, facts replaced or changed, conflicts opened, workers that
  ended (each read as finished, stuck or ended), pending items for the
  agent's project, and turns that ended on a quota. Older things are left
  out.

  The thread page stamps each visit (`Ontic.Sessions.visit/3`).

  The since card (C4a) and the context block read this same list. Building
  it reads records only: it starts no session, issues no bearer and writes
  no row. A work profile's list holds nothing from the personal domain and
  no retired fact (`Ontic.Tools.Visible`), also for an agent with no
  project: its workers, pending items and quota turns come from work
  projects, or from work-profile sessions with no project.
  """
  import Ecto.Query

  alias Ontic.Agents.Agent
  alias Ontic.{Context, Projects}
  alias Ontic.Ontology.{Conflict, Fact, Resolver}
  alias Ontic.Pending.Item
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias Ontic.Sessions.{Session, Turn}
  alias Ontic.Workers.Worker

  @newest 5
  @stuck ~w(crashed hung host_restarted quota login_expired error)a

  @type t :: %{
          from: DateTime.t() | nil,
          to: DateTime.t(),
          kinds: [%{kind: String.t(), count: pos_integer(), newest: [map()]}],
          changed: [map()],
          conflicts: [map()],
          workers: [
            %{ticket_ref: String.t(), title: String.t() | nil, state: String.t(), reason: atom()}
          ],
          pending: [%{kind: atom(), ref: String.t() | nil}],
          quota_turns: [%{seq: pos_integer(), ended_at: DateTime.t()}]
        }

  @doc """
  The since list of `agent` up to `now`, for a session on `domain`'s
  profiles, from the last visit to its canonical chat, or with `thread_id`
  to that project thread. A thread with no visit yet gets an empty list
  (except on session rotation, where it anchors on the previous session's
  last turn so viewing a thread right before rotating never zeroes out deltas).
  `:only` is the one domain that a link to another machine serves. Its list holds nothing of
  the other one, and is empty where that cannot be told.
  """
  @spec build(Agent.t(), DateTime.t(), :work | :personal, String.t() | nil, keyword()) :: t()
  def build(%Agent{} = agent, now, domain, thread_id \\ nil, opts \\ []) do
    from =
      case Keyword.fetch(opts, :from) do
        {:ok, value} -> value
        :error -> anchor(agent, thread_id, Keyword.get(opts, :previous))
      end

    case from do
      nil -> empty(nil, now)
      from -> served(agent, from, now, domain, opts[:only])
    end
  end

  # A work list holds nothing personal. A personal one holds both, so a link that serves only
  # that domain hears of the agent's own personal project alone.
  defp served(agent, from, now, domain, nil), do: collect(agent, from, now, domain, false)
  defp served(agent, from, now, _domain, :work), do: collect(agent, from, now, :work, false)

  defp served(agent, from, now, _domain, :personal) do
    case agent.project_id && Repo.get(Project, agent.project_id) do
      %Project{domain: :personal} -> collect(agent, from, now, :personal, true)
      _work_or_none -> empty(from, now)
    end
  end

  @doc """
  Computes the since anchor for `agent` / `thread_id`, anchored on
  `min(last_visit_at, prev_session_last_turn_at)` when rotating from a
  `previous` session so viewing the thread before rotating never zeroes out deltas.
  """
  @spec anchor(Agent.t(), String.t() | nil, Session.t() | nil) :: DateTime.t() | nil
  def anchor(%Agent{} = agent, thread_id \\ nil, previous \\ nil) do
    visit = last_visit(agent, thread_id)
    prev_turn_at = previous_last_turn_at(previous)

    cond do
      visit != nil and prev_turn_at != nil ->
        earlier(visit, prev_turn_at)

      visit != nil ->
        visit

      match?(%Session{end_reason: :handed_off}, previous) and prev_turn_at != nil ->
        prev_turn_at

      true ->
        nil
    end
  end

  defp previous_last_turn_at(%Session{id: id}) when is_binary(id) do
    case Repo.one(
           from t in Turn,
             where: t.session_id == ^id,
             order_by: [desc: t.seq],
             limit: 1,
             select: {t.ended_at, t.started_at}
         ) do
      {ended_at, started_at} -> ended_at || started_at
      nil -> nil
    end
  end

  defp previous_last_turn_at(_previous), do: nil

  defp earlier(a, b) do
    if DateTime.compare(a, b) == :gt, do: b, else: a
  end

  @doc """
  The newest `last_visit_at` on the sessions of the agent's canonical
  chat, or with `thread_id` of that project thread, or nil.
  """
  @spec last_visit(Agent.t(), String.t() | nil) :: DateTime.t() | nil
  def last_visit(%Agent{id: id}, thread_id \\ nil) do
    Repo.one(
      from s in Session,
        where: s.agent_id == ^id,
        where: ^Ontic.Sessions.thread_filter(thread_id),
        select: max(s.last_visit_at)
    )
  end

  defp empty(from, to),
    do: %{
      from: from,
      to: to,
      kinds: [],
      changed: [],
      conflicts: [],
      workers: [],
      pending: [],
      quota_turns: []
    }

  defp collect(agent, from, to, domain, own?) do
    project_id = agent.project_id

    # A fact about the project's node can be of another project.
    project = if not own?, do: project_id && Repo.get(Project, project_id)
    node_ids = if project, do: Projects.node_ids(project), else: []

    window = fn query, field ->
      where(query, [x], field(x, ^field) > ^from and field(x, ^field) <= ^to)
    end

    read = &(&1 |> in_project(project_id, node_ids) |> Context.fact_lines(domain, to))

    lines = fn query ->
      rows = query |> read.() |> Enum.reject(&activity?/1)
      Resolver.without_quiet(rows, & &1.fact, standing(rows, read))
    end

    {new_facts, changed, conflicts, workers, pending, quota_turns} =
      Repo.read_many([
        fn ->
          from(f in Fact, as: :fact)
          |> window.(:inserted_at)
          |> lines.()
        end,
        fn ->
          from(f in Fact, as: :fact, where: f.status == :replaced or f.agent_changed)
          |> window.(:updated_at)
          |> lines.()
        end,
        fn -> conflicts(from(c in Conflict) |> window.(:inserted_at), project_id, domain, to) end,
        fn ->
          workers(from(s in Session, as: :session) |> window.(:ended_at), project_id, domain)
        end,
        fn ->
          pending(
            from(i in Item, where: i.status == :open) |> window.(:inserted_at),
            project_id,
            domain,
            to
          )
        end,
        fn -> quota_turns(from(t in Turn) |> window.(:ended_at), project_id, domain) end
      ])

    kinds =
      new_facts
      |> Enum.group_by(& &1.kind)
      |> Enum.sort_by(fn {kind, _} -> kind end)
      |> Enum.map(fn {kind, lines} ->
        %{kind: kind, count: length(lines), newest: Enum.take(lines, @newest)}
      end)

    %{
      from: from,
      to: to,
      kinds: kinds,
      changed: changed,
      conflicts: conflicts,
      workers: workers,
      pending: pending,
      quota_turns: quota_turns
    }
  end

  # Everything that stands about the decisions in `rows`, also from before
  # the window.
  defp standing(rows, read) do
    case for(%{kind: "decision", subject_id: id} <- rows, uniq: true, do: id) do
      [] ->
        []

      ids ->
        read.(from f in Fact, as: :fact, where: f.subject_id in ^ids and f.status != :replaced)
    end
  end

  defp activity?(row) do
    row.predicate == "belongs_to" or
      (row.predicate == "status" and row.value_text in ["accepted", "active"]) or
      Resolver.activity?(row.kind, row.fact)
  end

  # A project's facts: those it concerns and those about its node or its
  # repo node, on either side.
  defp in_project(query, nil, _node_ids), do: query

  defp in_project(query, id, node_ids),
    do:
      where(
        query,
        [fact: f],
        f.project_id == ^id or f.subject_id in ^node_ids or f.object_node_id in ^node_ids
      )

  @doc false
  def conflicts(query, project_id, domain, now) do
    query
    |> where([c], c.status == :open)
    |> then(&if(project_id, do: where(&1, [c], c.project_id == ^project_id), else: &1))
    |> order_by([c], asc: c.inserted_at, asc: c.fact_a_id)
    |> Repo.all()
    |> then(fn conflicts ->
      seen = Context.visible(Enum.flat_map(conflicts, &[&1.fact_a_id, &1.fact_b_id]), domain, now)

      for c <- conflicts, Map.has_key?(seen, c.fact_a_id), Map.has_key?(seen, c.fact_b_id) do
        %{a: seen[c.fact_a_id], b: seen[c.fact_b_id]}
      end
    end)
  end

  defp workers(query, project_id, domain) do
    query
    |> where([s], s.kind == :worker and s.status == :ended)
    |> then(&if(project_id, do: where(&1, [s], s.project_id == ^project_id), else: &1))
    |> session_domain(domain)
    |> join(:left, [s], w in Worker, on: w.ticket_ref == s.ticket_ref)
    |> order_by([s], asc_nulls_last: s.ended_at, asc: s.ticket_ref)
    |> select([s, ..., w], {s.ticket_ref, s.end_reason, w.title})
    |> Repo.all()
    |> Enum.map(fn {ticket_ref, end_reason, title} ->
      %{
        ticket_ref: ticket_ref,
        title: title,
        state: state(end_reason),
        reason: end_reason
      }
    end)
  end

  defp state(:finished), do: "finished"
  defp state(reason) when reason in @stuck, do: "stuck"
  defp state(_reason), do: "ended"

  # A work list keeps a session of a work project, or one with no project
  # that ran on a work profile. The query names its session binding.
  defp session_domain(query, :personal), do: query

  defp session_domain(query, :work) do
    from [session: s] in query,
      left_join: p in Project,
      on: p.id == s.project_id,
      where: (not is_nil(p.id) and p.domain == :work) or (is_nil(p.id) and s.domain == :work)
  end

  @doc false
  def pending(query, project_id, domain, now) do
    items =
      query
      |> then(&if(project_id, do: where(&1, [i], i.project_id == ^project_id), else: &1))
      |> item_domain(domain)
      |> order_by([i], asc: i.inserted_at, asc: i.kind)
      |> Repo.all()

    seen = Context.visible(Enum.flat_map(items, &fact_ids/1), domain, now)

    for item <- items, Enum.all?(fact_ids(item), &Map.has_key?(seen, &1)) do
      %{kind: item.kind, ref: item.refs["hold"]}
    end
  end

  # A work list keeps the items of work projects.
  defp item_domain(query, :personal), do: query

  defp item_domain(query, :work) do
    from i in query, join: p in Project, on: p.id == i.project_id, where: p.domain == :work
  end

  defp fact_ids(%Item{refs: refs}) do
    List.wrap(refs["fact_id"]) ++
      List.wrap(refs["fact_ids"]) ++
      List.wrap(refs["rule_ids"]) ++
      List.wrap(refs["fact_a_id"]) ++ List.wrap(refs["fact_b_id"])
  end

  defp quota_turns(query, project_id, domain) do
    query
    |> where([t], t.stop_reason == "quota")
    |> then(&if(project_id, do: where(&1, [t], t.project_id == ^project_id), else: &1))
    |> join(:inner, [t], s in Session, as: :session, on: s.id == t.session_id)
    |> session_domain(domain)
    |> order_by([t], asc_nulls_last: t.ended_at, asc: t.seq)
    |> select([t], %{seq: t.seq, ended_at: t.ended_at})
    |> Repo.all()
  end
end
