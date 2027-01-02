defmodule Ontic.Context.Snapshot do
  @moduledoc """
  Pure structured world-memory assembler shared by `Ontic.Context` (prompt
  injection into `<ontic-context>`) and the Inspector Context tab.

  Reads durable records only (never starts sessions or mutates state) and
  enforces domain isolation (`:work` sessions never see `:personal` facts,
  commitments, PR watches, watches, workers, helpers, asks, or checkpoints).
  """
  import Ecto.Query

  alias Ontic.{Agents, Domains, Helpers, Holds, Memory, People, Projects, Repo, Threads}
  alias Ontic.Context.{Checkpoint, Handoff, Since, TruthSet}
  alias Ontic.Holds.Hold
  alias Ontic.Memory.StartList
  alias Ontic.Ontology.{Conflict, FactSource, Kind, Resolver, Source}
  alias Ontic.Pending.Item
  alias Ontic.Projects.Project
  alias Ontic.PrWatcher.Watch, as: PrWatch
  alias Ontic.Schedules.{Run, Schedule}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread
  alias Ontic.Watches.Watch
  alias Ontic.Workers.{Commitment, Promise, Worker}

  @brief_tokens 6_000
  @decision_days 30
  @global_fact_limit 200
  @list_limit 20
  @failed_worker_window_seconds 86_400
  @stuck_reasons ~w(crashed hung quota login_expired error)a

  @type t :: %{
          agent: Ontic.Agents.Agent.t() | nil,
          project: Project.t() | nil,
          thread_id: String.t() | nil,
          domain: :work | :personal,
          now: DateTime.t(),
          facts: %{
            project_state: [map()],
            people: [map()],
            decisions: [map()],
            reference: [map()],
            all: [map()],
            total_count: non_neg_integer(),
            kept_count: non_neg_integer(),
            pins: [map()]
          },
          commitments: [map()],
          pr_watches: [map()],
          watches: [map()],
          workers: [map()],
          helpers: [map()],
          asks: [map()],
          conflicts: [map()],
          active_threads: [map()],
          checkpoint: Checkpoint.t() | nil,
          stats: %{
            facts: non_neg_integer(),
            commitments: non_neg_integer(),
            pr_watches: non_neg_integer(),
            watches: non_neg_integer(),
            workers: non_neg_integer(),
            helpers: non_neg_integer(),
            asks: non_neg_integer()
          }
        }

  @doc """
  Builds a structured world-memory snapshot for a `%Thread{}`, `%Session{}`,
  keyword options, or map.

  Supported options:
    * `:agent` — `%Ontic.Agents.Agent{}` (resolved from thread/session when omitted)
    * `:project` — `%Ontic.Projects.Project{}` or `nil`
    * `:thread_id` — project/standalone thread UUID or `nil`
    * `:domain` — `:work | :personal` (default `:work`)
    * `:now` — reference timestamp (default `DateTime.utc_now()`)
    * `:prior` — map of `ref => digest` already sent in earlier turns (default `%{}`)
    * `:token_budget` — fact line token budget (default `#{@brief_tokens}`)
  """
  @spec build(Thread.t() | Session.t() | keyword() | map(), keyword()) :: t()
  def build(input, extra_opts \\ [])

  def build(%Thread{} = thread, extra_opts) do
    agent = Keyword.get_lazy(extra_opts, :agent, fn -> Agents.get(thread.agent_id) end)

    project =
      Keyword.get_lazy(extra_opts, :project, fn ->
        thread.project_id && Repo.get(Project, thread.project_id)
      end)

    domain = Keyword.get_lazy(extra_opts, :domain, fn -> Threads.domain(thread) end)

    opts =
      Keyword.merge(
        [agent: agent, project: project, thread_id: thread.id, domain: domain],
        extra_opts
      )

    build(opts, [])
  end

  def build(%Session{} = session, extra_opts) do
    agent = Keyword.get_lazy(extra_opts, :agent, fn -> Agents.get(session.agent_id) end)

    project =
      Keyword.get_lazy(extra_opts, :project, fn ->
        session.project_id && Repo.get(Project, session.project_id)
      end)

    domain =
      Keyword.get_lazy(extra_opts, :domain, fn ->
        session.domain || Domains.reads(session)
      end)

    opts =
      Keyword.merge(
        [agent: agent, project: project, thread_id: session.thread_id, domain: domain],
        extra_opts
      )

    build(opts, [])
  end

  def build(%{} = map, extra_opts) do
    opts = map |> Map.to_list() |> Keyword.merge(extra_opts)
    build(opts, [])
  end

  def build(opts, extra_opts) when is_list(opts) do
    opts = Keyword.merge(opts, extra_opts)
    agent = Keyword.get(opts, :agent)
    project = Keyword.get(opts, :project)
    thread_id = Keyword.get(opts, :thread_id)
    domain = Keyword.get(opts, :domain, :work)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    prior = Keyword.get(opts, :prior, %{})
    budget = Keyword.get(opts, :token_budget, @brief_tokens)

    facts = build_facts(project, domain, now, prior, budget)
    commitments = build_commitments(agent, project, thread_id, domain, now)
    pr_watches = build_pr_watches(agent, project, thread_id, domain)
    watches = build_watches(agent, project, thread_id, domain)
    workers = build_workers(project, domain, now)
    helpers = build_helpers(project, thread_id, domain)
    asks = build_asks(project, domain, now)
    conflicts = build_conflicts(project, domain, now)
    active_threads = build_active_threads(project, thread_id)
    checkpoint = build_checkpoint(agent, project, thread_id, domain, now)

    stats = %{
      facts: facts.kept_count,
      commitments: length(commitments),
      pr_watches: length(pr_watches),
      watches: length(watches),
      workers: length(workers),
      helpers: length(helpers),
      asks: length(asks)
    }

    %{
      agent: agent,
      project: project,
      thread_id: thread_id,
      domain: domain,
      now: now,
      facts: facts,
      commitments: commitments,
      pr_watches: pr_watches,
      watches: watches,
      workers: workers,
      helpers: helpers,
      asks: asks,
      conflicts: conflicts,
      active_threads: active_threads,
      checkpoint: checkpoint,
      stats: stats
    }
  end

  @doc """
  Selects standing facts for `project` (or global/cross-project facts when `project`
  is `nil`) in `domain` as of `now`, within `budget` tokens, returning structured
  sections and `TruthSet` pins.
  """
  @spec build_facts(Project.t() | nil, :work | :personal, DateTime.t(), map(), pos_integer()) ::
          map()
  def build_facts(project, domain, now, prior \\ %{}, budget \\ @brief_tokens, opts \\ []) do
    in_order? = Keyword.get(opts, :start_list, StartList.on?() && :in_order) == :in_order

    if in_order?,
      do: in_order(project, domain, now, prior, min(budget, StartList.tokens())),
      else: by_date(project, domain, now, prior, budget)
  end

  # The owner's words, then decisions, rules and traps, then notes
  # (ontic.runtime.session.req.start_list).
  defp in_order(project, domain, now, prior, budget) do
    rows =
      project
      |> start_rows(domain, now)
      |> Enum.reject(&(Resolver.activity?(&1.kind, &1.fact) or &1.status == :replaced))

    names = if project, do: nil, else: project_names(rows)
    {kept, total} = StartList.pick(rows, {:agent, domain}, tokens: budget, projects: names)

    pins = for row <- kept, do: TruthSet.pin(row.fact, row.kind)
    retained = for pin <- pins, prior[pin.ref] == pin.digest, into: MapSet.new(), do: pin.ref
    shown = Enum.reject(kept, &MapSet.member?(retained, &1.ref))

    %{
      start_list: shown,
      project_state: [],
      people: [],
      decisions: Enum.filter(shown, &(&1.kind == "decision")),
      reference: Enum.reject(shown, &(&1.kind == "decision")),
      all: shown,
      total_count: total,
      kept_count: length(kept),
      pins: pins
    }
  end

  # A project reads its own facts and the sentences kept for every project. A chat
  # without one reads those sentences and what the owner said in any project.
  defp start_rows(project, domain, now) do
    base =
      from(
        [fact: f, subject: s, object: o] in Ontic.Tools.Visible.domain_facts(
          visibility(domain, now, project)
        ),
        join: k in Kind,
        on: k.key == s.kind_key and k.status == :approved,
        where: is_nil(f.retired_at) and is_nil(s.retired_at) and is_nil(o.retired_at),
        where: f.inserted_at <= ^now and f.status != :replaced
      )

    everywhere =
      dynamic(
        [fact: f],
        is_nil(f.project_id) and
          (f.predicate == "agreement" or
             (f.predicate == "note" and
                (f.review in [:confirmed, :corrected] or
                   fragment("?->>'role'", f.qualifiers) in ["rule", "trap"])))
      )

    mine =
      if project do
        ids = Projects.node_ids(project)

        dynamic(
          [fact: f],
          f.project_id == ^project.id or f.subject_id in ^ids or f.object_node_id in ^ids
        )
      else
        dynamic(
          [fact: f],
          f.review in [:confirmed, :corrected] and f.predicate in ["agreement", "note"]
        )
      end

    base |> where(^dynamic(^everywhere or ^mine)) |> line_rows()
  end

  defp project_names(rows) do
    ids = for %{project_id: id} when is_binary(id) <- rows, uniq: true, do: id
    Repo.all(from p in Project, where: p.id in ^ids, select: {p.id, p.name}) |> Map.new()
  end

  defp by_date(project, domain, now, prior, budget) do
    facts = fetch_facts(project, domain, now)

    project_node_id = project && project.node_id

    project_state =
      if project_node_id do
        for line <- facts,
            line.subject_id == project_node_id,
            not (line.predicate == "status" and line.value_text == "active"),
            do: Map.put(line, :at, line.inserted_at)
      else
        []
      end

    people =
      for(line <- facts, line.kind == "person", do: Map.put(line, :at, line.inserted_at))
      |> with_handles()

    decisions = select_decisions(facts, domain, now)

    reference =
      for line <- facts,
          line.subject_id != project_node_id,
          line.kind not in ["person", "decision"],
          not (line.kind == "project" and line.predicate == "status" and
                 line.value_text == "active"),
          do: Map.put(line, :at, line.inserted_at)

    lines =
      (project_state ++ people ++ decisions ++ reference)
      |> Enum.group_by(& &1.subject_id)
      |> Enum.flat_map(fn {_, group} -> Resolver.claims(group) end)

    kept = capped(lines, budget)
    kept_filter = &Enum.filter(&1, fn line -> MapSet.member?(kept, line.id) end)

    pins = for row <- kept_filter.(lines), do: TruthSet.pin(row.fact, row.kind)
    retained = for pin <- pins, prior[pin.ref] == pin.digest, into: MapSet.new(), do: pin.ref
    shown = fn rows -> Enum.reject(kept_filter.(rows), &MapSet.member?(retained, &1.ref)) end

    shown_state = shown.(project_state)
    shown_people = shown.(people)
    shown_decisions = shown.(decisions)
    shown_reference = shown.(reference)

    %{
      project_state: shown_state,
      people: shown_people,
      decisions: shown_decisions,
      reference: shown_reference,
      all: shown_state ++ shown_people ++ shown_decisions ++ shown_reference,
      total_count: length(lines),
      kept_count: MapSet.size(kept),
      pins: pins
    }
  end

  @doc "The tokens a brief's facts may take."
  def brief_tokens, do: @brief_tokens

  @doc "The token estimate of a line, at four bytes per token rounded up."
  @spec tokens(String.t()) :: non_neg_integer()
  def tokens(text), do: div(byte_size(text) + 1 + 3, 4)

  ## Facts

  # Old decisions come too, since they can replace one still shown.
  # select_decisions/3 drops their own lines.
  defp fetch_facts(%Project{} = project, domain, now) do
    node_ids = Projects.node_ids(project)

    from(
      [fact: f, subject: s, object: o] in Ontic.Tools.Visible.domain_facts(
        visibility(domain, now, project)
      ),
      join: k in Kind,
      on: k.key == s.kind_key and k.status == :approved,
      where:
        f.project_id == ^project.id or f.subject_id in ^node_ids or
          f.object_node_id in ^node_ids,
      where: is_nil(f.retired_at) and is_nil(s.retired_at) and is_nil(o.retired_at),
      where: f.inserted_at <= ^now and f.status != :replaced
    )
    |> line_rows()
    |> filter_and_format_facts()
  end

  defp fetch_facts(nil, domain, now) do
    cutoff = DateTime.add(now, -@decision_days * 86_400, :second)

    from(
      [fact: f, subject: s, object: o] in Ontic.Tools.Visible.domain_facts(
        visibility(domain, now)
      ),
      join: k in Kind,
      on: k.key == s.kind_key and k.status == :approved,
      where: is_nil(f.retired_at) and is_nil(s.retired_at) and is_nil(o.retired_at),
      where: f.inserted_at <= ^now and f.status != :replaced,
      where:
        (is_nil(f.project_id) and
           (s.kind_key != "decision" or is_nil(f.valid_from) or f.valid_from >= ^cutoff or
              f.review in [:confirmed, :corrected])) or
          (s.kind_key == "decision" and
             (is_nil(f.valid_from) or f.valid_from >= ^cutoff or
                f.review in [:confirmed, :corrected])) or
          f.review in [:confirmed, :corrected],
      limit: @global_fact_limit
    )
    |> line_rows()
    |> filter_and_format_facts()
  end

  defp filter_and_format_facts(rows) do
    rows =
      rows
      |> Enum.reject(&Resolver.activity?(&1.kind, &1.fact))
      |> Enum.reject(&(&1.predicate == "belongs_to" or &1.status == :replaced))
      |> Resolver.without_quiet(& &1.fact)

    replacements = Resolver.replacements(for row <- rows, do: {row.fact, row.subject})

    for row <- rows do
      line = format_fact_line(row)
      by = Resolver.superseded_words(Map.get(replacements, row.subject_id, []))
      if by, do: %{line | text: "#{line.text} (superseded by #{by})"}, else: line
    end
  end

  @doc false
  def line_rows(query) do
    from([fact: f, subject: s, object: o] in query,
      order_by: [desc: f.inserted_at, asc: f.ref],
      select: %{
        fact: f,
        id: f.id,
        ref: f.ref,
        status: f.status,
        agent_changed: f.agent_changed,
        review: f.review,
        predicate: f.predicate,
        value_text: f.value_text,
        valid_from: f.valid_from,
        inserted_at: f.inserted_at,
        subject_id: f.subject_id,
        project_id: f.project_id,
        kind: s.kind_key,
        subject: s.name,
        object: o.name
      }
    )
    |> Ontic.Ontology.with_needs_review()
    |> Repo.all()
    |> Enum.map(fn row ->
      %{row | fact: %{row.fact | needs_review: row.needs_review, ended_there: row.ended_there}}
    end)
    |> with_writers()
  end

  # Who wrote a fact comes from the ledger, or from the machine it came from.
  defp with_writers(rows) do
    writers = Memory.writers(for row <- rows, do: row.id)

    for row <- rows do
      {kind, name} = writers[row.id] || {nil, row.fact.written_by}
      Map.merge(row, %{author: name, writer: kind, by_owner?: kind == :owner})
    end
  end

  # What an agent wrote or the backfill collected says so until the owner confirms it.
  defp unconfirmed(row) do
    if row.review in [:confirmed, :corrected] or StartList.record?(row.predicate) or
         trusted_writer?(row),
       do: "",
       else: " (#{row.author}, unconfirmed)"
  end

  # The ledger says what kind of writer it was. A fact from a linked machine has only a name, and
  # the owner's word there waits for their review here while linked facts do not count.
  defp trusted_writer?(%{writer: nil, author: name}) do
    name == nil or
      (name in ["Ontic", Ontic.Identity.display_name()] and
         Ontic.Safety.Switches.on?(:linked_facts))
  end

  defp trusted_writer?(%{writer: kind}), do: kind in [:owner, :system]

  @doc false
  def format_fact_line(row) do
    reason = Resolver.reason(row.fact)
    object = row.object || row.value_text || ""
    object = if reason, do: "#{object} (#{reason})", else: object
    replaced = if row.status == :replaced, do: " (replaced)", else: ""

    label =
      case row.fact do
        %{predicate: "agreement", qualifiers: %{"role" => "delegated", "note" => note}} ->
          "delegated agent decision (#{note})"

        %{predicate: "agreement", qualifiers: %{"role" => "provisional"}} ->
          "provisional inference"

        _ ->
          String.replace(row.predicate, "_", " ")
      end

    Map.put(
      row,
      :text,
      "- #{row.subject}: #{label} #{object}#{unconfirmed(row)} [[#{row.ref}]]#{replaced}"
    )
  end

  defp with_handles([]), do: []

  defp with_handles(people) do
    accounts = people |> Enum.map(& &1.subject_id) |> People.accounts_by_node()

    {lines, _left} =
      Enum.map_reduce(people, accounts, fn line, left ->
        case Map.pop(left, line.subject_id) do
          {nil, left} -> {line, left}
          {linked, left} -> {%{line | text: line.text <> handles(linked)}, left}
        end
      end)

    lines
  end

  defp handles(accounts) do
    " (accounts: " <>
      Enum.map_join(accounts, ", ", &"#{People.system_name(&1.system)} #{&1.external_id}") <>
      ")"
  end

  defp select_decisions(facts, domain, now) do
    cutoff = DateTime.add(now, -@decision_days * 86_400, :second)
    lines = Enum.filter(facts, &(&1.kind == "decision"))
    undated = for line <- lines, line.valid_from == nil, do: line.id
    observed = earliest_observed(undated, domain)

    lines
    |> Enum.map(&Map.put(&1, :at, &1.valid_from || observed[&1.id]))
    |> Enum.filter(&(&1.at != nil and (DateTime.compare(&1.at, cutoff) != :lt or reviewed?(&1))))
    |> Enum.sort_by(&{&1.at, &1.ref}, &newest_first/2)
  end

  defp reviewed?(line), do: line.review in [:confirmed, :corrected] and line.status != :replaced

  defp earliest_observed([], _domain), do: %{}

  defp earliest_observed(ids, domain) do
    from(fs in FactSource,
      join: s in Source,
      on: s.id == fs.source_id,
      left_join: p in Project,
      on: p.id == s.project_id,
      where: fs.fact_id in ^ids and not is_nil(s.observed_at),
      group_by: fs.fact_id,
      select: {fs.fact_id, min(s.observed_at)}
    )
    |> work_sources(domain)
    |> Repo.all()
    |> Map.new()
  end

  defp work_sources(query, :work),
    do: where(query, [_fs, _s, p], is_nil(p.id) or p.domain == :work)

  defp work_sources(query, _domain), do: query

  defp capped(lines, budget) do
    lines
    |> Enum.sort_by(&{&1.at, &1.ref}, &newest_first/2)
    |> Enum.reduce_while({budget, MapSet.new()}, fn line, {left, kept} ->
      cost = tokens(line.text)

      if cost > left,
        do: {:halt, {left, kept}},
        else: {:cont, {left - cost, MapSet.put(kept, line.id)}}
    end)
    |> elem(1)
  end

  ## Commitments & Agent Promises

  defp build_commitments(agent, project, thread_id, domain, now) do
    promises = query_promises(agent, project, thread_id, domain, now)
    tickets = query_ticket_commitments(project, domain, now)

    (tickets ++ promises)
    |> Enum.uniq_by(&{&1.kind, &1.id})
    |> Enum.take(@list_limit)
  end

  defp query_promises(agent, project, thread_id, domain, now) do
    base =
      from(p in Promise,
        where: p.status in [:open, :blocked] and p.inserted_at <= ^now,
        order_by: [asc_nulls_last: p.due_at, desc: p.inserted_at, asc: p.summary],
        limit: @list_limit
      )
      |> filter_promise_domain(domain, project)
      |> filter_promise_scope(agent, project, thread_id)

    Repo.all(base)
    |> Enum.map(fn p ->
      %{
        kind: :promise,
        id: p.id,
        ref: nil,
        summary: p.summary,
        next_action: p.next_action,
        status: p.status,
        due_at: p.due_at,
        reminded_at: p.reminded_at,
        wake_trigger: p.wake_trigger,
        failure: if(p.status == :blocked, do: p.next_action || "Blocked"),
        project_id: p.project_id,
        thread_id: p.thread_id,
        domain: p.domain
      }
    end)
  end

  defp filter_promise_domain(query, :personal, _project), do: query

  defp filter_promise_domain(query, :work, project) do
    shared_id = project && Domains.shared_project_id(:work, project.id)

    base =
      from p in query,
        left_join: proj in Project,
        on: proj.id == p.project_id,
        where: p.domain == :work

    if is_binary(shared_id) do
      where(
        base,
        [p, proj],
        is_nil(p.project_id) or proj.domain == :work or p.project_id == ^shared_id
      )
    else
      where(base, [p, proj], is_nil(p.project_id) or proj.domain == :work)
    end
  end

  defp filter_promise_scope(query, _agent, %Project{id: pid}, thread_id)
       when is_binary(thread_id) do
    where(query, [p], p.thread_id == ^thread_id or (p.project_id == ^pid and is_nil(p.thread_id)))
  end

  defp filter_promise_scope(query, %{id: aid}, %Project{id: pid}, nil) do
    where(query, [p], p.project_id == ^pid or (p.agent_id == ^aid and is_nil(p.thread_id)))
  end

  defp filter_promise_scope(query, nil, %Project{id: pid}, nil) do
    where(query, [p], p.project_id == ^pid)
  end

  defp filter_promise_scope(query, %{slug: "chief-of-staff"}, nil, thread_id)
       when is_binary(thread_id) do
    where(query, [p], p.thread_id == ^thread_id or is_nil(p.project_id))
  end

  defp filter_promise_scope(query, _agent, nil, thread_id) when is_binary(thread_id) do
    where(query, [p], p.thread_id == ^thread_id)
  end

  defp filter_promise_scope(query, _agent, nil, nil), do: query

  defp query_ticket_commitments(%Project{} = project, domain, now) do
    shared_id = Domains.shared_project_id(domain, project.id)

    if domain == :personal or project.domain == :work or shared_id == project.id do
      project.id
      |> latest_open_ticket_commitments(now)
      |> Enum.map(&format_ticket_commitment(&1, now))
    else
      []
    end
  end

  defp query_ticket_commitments(nil, domain, now) do
    projects_query =
      case domain do
        :work -> from(p in Project, where: p.domain == :work, select: p.id)
        :personal -> from(p in Project, select: p.id)
      end

    project_ids = Repo.all(projects_query)

    if project_ids == [] do
      []
    else
      from(c in Commitment,
        left_join: newer in Commitment,
        on:
          newer.project_id == c.project_id and newer.ticket == c.ticket and
            newer.revision > c.revision and newer.inserted_at <= ^now,
        where:
          c.project_id in ^project_ids and is_nil(newer.id) and is_nil(c.cancelled_at) and
            c.instruction != "verify" and c.inserted_at <= ^now,
        order_by: [desc: c.updated_at, desc: c.inserted_at],
        limit: @list_limit
      )
      |> Repo.all()
      |> Enum.map(&format_ticket_commitment(&1, now))
    end
  end

  defp latest_open_ticket_commitments(project_id, now) do
    from(c in Commitment,
      left_join: newer in Commitment,
      on:
        newer.project_id == c.project_id and newer.ticket == c.ticket and
          newer.revision > c.revision and newer.inserted_at <= ^now,
      where:
        c.project_id == ^project_id and is_nil(newer.id) and is_nil(c.cancelled_at) and
          c.instruction != "verify" and c.inserted_at <= ^now,
      order_by: [desc: c.updated_at, desc: c.inserted_at],
      limit: @list_limit
    )
    |> Repo.all()
  end

  defp format_ticket_commitment(%Commitment{} = c, now) do
    status =
      cond do
        is_binary(c.failure) and c.failure != "" -> :failed
        c.instruction == "hold" -> :blocked
        c.dispatch_after && DateTime.compare(c.dispatch_after, now) == :gt -> :pending_undo
        true -> :open
      end

    %{
      kind: :ticket,
      id: c.id,
      ref: c.ticket,
      summary: c.outcome,
      next_action: nil,
      status: status,
      due_at: nil,
      reminded_at: nil,
      wake_trigger: :worker_done,
      failure: c.failure,
      project_id: c.project_id,
      thread_id: nil,
      domain: nil
    }
  end

  ## Active PR Watches

  defp build_pr_watches(agent, project, thread_id, domain) do
    base =
      from(w in PrWatch,
        where: w.status == :active,
        order_by: [asc: w.repo_slug, asc: w.pr_number, asc: w.inserted_at],
        limit: @list_limit
      )
      |> then(fn q -> if domain == :work, do: where(q, [w], w.domain == :work), else: q end)
      |> filter_pr_watch_scope(agent, project, thread_id)

    Repo.all(base)
    |> Enum.map(fn w ->
      %{
        id: w.id,
        repo_slug: w.repo_slug,
        pr_number: w.pr_number,
        title: get_in(w.details || %{}, ["title"]),
        status: w.status,
        checks_state: w.checks_state,
        review_state: w.review_state,
        mergeable: w.mergeable,
        wake_on: w.wake_on || [],
        last_event_summary: w.last_event_summary,
        target_kind: w.target_kind,
        target_ref: w.target_ref,
        domain: w.domain
      }
    end)
  end

  defp filter_pr_watch_scope(query, agent, %Project{} = project, thread_id) do
    worker_refs =
      Repo.all(
        from w in Worker,
          where: w.project_id == ^project.id,
          select: w.ticket_ref
      )

    agent_id = agent && agent.id
    repo_key = project.repo_key

    cond_expr =
      dynamic([w], w.target_kind == :worker and w.target_ref in ^worker_refs)

    cond_expr =
      if is_binary(thread_id),
        do: dynamic([w], ^cond_expr or (w.target_kind == :thread and w.target_ref == ^thread_id)),
        else: cond_expr

    cond_expr =
      if is_binary(agent_id),
        do: dynamic([w], ^cond_expr or (w.target_kind == :agent and w.target_ref == ^agent_id)),
        else: cond_expr

    cond_expr =
      if is_binary(repo_key) and repo_key != "",
        do: dynamic([w], ^cond_expr or w.repo_slug == ^repo_key),
        else: cond_expr

    where(query, ^cond_expr)
  end

  defp filter_pr_watch_scope(query, %{slug: "chief-of-staff"}, nil, _thread_id), do: query

  defp filter_pr_watch_scope(query, agent, nil, thread_id) when is_binary(thread_id) do
    agent_id = agent && agent.id

    if is_binary(agent_id) do
      where(
        query,
        [w],
        (w.target_kind == :thread and w.target_ref == ^thread_id) or
          (w.target_kind == :agent and w.target_ref == ^agent_id)
      )
    else
      where(query, [w], w.target_kind == :thread and w.target_ref == ^thread_id)
    end
  end

  defp filter_pr_watch_scope(query, _agent, nil, nil), do: query

  ## Standing Watches & Routines (Schedules)

  defp build_watches(agent, project, thread_id, domain) do
    standing = query_standing_watches(agent, project, thread_id, domain)
    routines = query_routines(agent, project, thread_id, domain)
    Enum.take(standing ++ routines, @list_limit)
  end

  defp query_standing_watches(agent, project, thread_id, domain) do
    from(w in Watch,
      where: w.status in [:active, :paused],
      order_by: [asc_nulls_last: w.next_run_at, asc: w.inserted_at],
      limit: @list_limit
    )
    |> then(fn q -> if domain == :work, do: where(q, [w], w.domain == :work), else: q end)
    |> filter_watch_scope(agent, project, thread_id)
    |> Repo.all()
    |> Enum.map(fn w ->
      last_finding =
        cond do
          w.held != nil -> "held (#{w.held})"
          w.runs_count > 0 -> "#{w.runs_count} runs"
          true -> nil
        end

      %{
        id: w.id,
        kind: :watch,
        watch_kind: w.kind,
        label: w.label,
        status: w.status,
        next_run_at: w.next_run_at,
        last_run_at: w.last_run_at,
        stop_condition: w.stop_condition,
        cron: nil,
        last_finding: last_finding,
        domain: w.domain
      }
    end)
  end

  defp filter_watch_scope(query, _agent, %Project{id: pid}, thread_id)
       when is_binary(thread_id) do
    where(
      query,
      [w],
      (w.target_type == :thread and w.target_id == ^thread_id) or w.project_id == ^pid
    )
  end

  defp filter_watch_scope(query, %{id: aid}, %Project{id: pid}, nil) do
    where(
      query,
      [w],
      w.project_id == ^pid or (w.target_type == :agent and w.target_id == ^aid)
    )
  end

  defp filter_watch_scope(query, nil, %Project{id: pid}, nil),
    do: where(query, [w], w.project_id == ^pid)

  defp filter_watch_scope(query, %{slug: "chief-of-staff"}, nil, _thread_id), do: query

  defp filter_watch_scope(query, agent, nil, thread_id) when is_binary(thread_id) do
    agent_id = agent && agent.id

    if is_binary(agent_id) do
      where(
        query,
        [w],
        (w.target_type == :thread and w.target_id == ^thread_id) or
          (w.target_type == :agent and w.target_id == ^agent_id)
      )
    else
      where(query, [w], w.target_type == :thread and w.target_id == ^thread_id)
    end
  end

  defp filter_watch_scope(query, _agent, nil, nil), do: query

  defp query_routines(agent, project, thread_id, domain) do
    schedules =
      from(s in Schedule,
        where: s.enabled == true and is_nil(s.deleted_at),
        order_by: [asc_nulls_last: s.next_run_at, asc: s.inserted_at],
        limit: @list_limit
      )
      |> then(fn q -> if domain == :work, do: where(q, [s], s.domain == :work), else: q end)
      |> filter_schedule_scope(agent, project, thread_id)
      |> Repo.all()

    latest_runs = latest_schedule_runs(Enum.map(schedules, & &1.id))

    Enum.map(schedules, fn s ->
      run = latest_runs[s.id]

      last_finding =
        case run do
          %{status: :failed, error: err} when is_binary(err) and err != "" -> "failed (#{err})"
          %{status: status} -> "last run #{status}"
          nil -> nil
        end

      %{
        id: s.id,
        kind: :routine,
        watch_kind: :routine,
        label: s.name,
        status: :active,
        next_run_at: s.next_run_at,
        last_run_at: run && (run.finished_at || run.started_at),
        stop_condition: nil,
        cron: s.cron,
        last_finding: last_finding,
        domain: s.domain
      }
    end)
  end

  defp filter_schedule_scope(query, %{id: aid}, %Project{id: pid}, _thread_id) do
    where(query, [s], s.project_id == ^pid or s.agent_id == ^aid)
  end

  defp filter_schedule_scope(query, nil, %Project{id: pid}, _thread_id) do
    where(query, [s], s.project_id == ^pid)
  end

  defp filter_schedule_scope(query, %{slug: "chief-of-staff"}, nil, _thread_id), do: query

  defp filter_schedule_scope(query, %{id: aid}, nil, thread_id) when is_binary(thread_id) do
    where(query, [s], s.thread_id == ^thread_id or s.agent_id == ^aid)
  end

  defp filter_schedule_scope(query, nil, nil, thread_id) when is_binary(thread_id) do
    where(query, [s], s.thread_id == ^thread_id)
  end

  defp filter_schedule_scope(query, _agent, nil, nil), do: query

  defp latest_schedule_runs([]), do: %{}

  defp latest_schedule_runs(ids) do
    newest = Repo.newest(from(r in Run, where: r.schedule_id in ^ids), [:schedule_id])

    Repo.all(from r in Run, where: r.id in subquery(newest))
    |> Map.new(&{&1.schedule_id, &1})
  end

  ## Workers (live / blocked / recently-failed)

  defp build_workers(project, domain, now) do
    recent_cutoff = DateTime.add(now, -@failed_worker_window_seconds, :second)

    worker_rows =
      from(w in Worker,
        left_join: s in Session,
        on: s.id == w.session_id,
        left_join: p in Project,
        on: p.id == w.project_id,
        where: is_nil(w.stopped_at),
        where:
          w.status in [:queued, :starting] or
            (not is_nil(s.id) and s.status != :ended) or
            (w.status == :failed and w.updated_at >= ^recent_cutoff) or
            (not is_nil(s.id) and s.status == :ended and s.end_reason in ^@stuck_reasons and
               s.ended_at >= ^recent_cutoff and
               (is_nil(w.stage) or w.stage != :merged or
                  (s.ended_at > w.merged_at and s.ended_at > ^Worker.goes_on_since()))),
        order_by: [asc: w.inserted_at, asc: w.ticket_ref],
        limit: @list_limit,
        select: {w, s}
      )
      |> filter_worker_scope(project, domain)
      |> Repo.all()

    seen_refs = MapSet.new(worker_rows, fn {w, _s} -> w.ticket_ref end)

    # Also include live worker sessions that have no `workers` row (e.g. test fixtures).
    orphan_sessions =
      from(s in Session,
        left_join: p in Project,
        on: p.id == s.project_id,
        where: s.kind == :worker and s.status != :ended,
        order_by: [asc_nulls_last: s.started_at, asc: s.ticket_ref],
        limit: @list_limit
      )
      |> filter_orphan_worker_session_scope(project, domain)
      |> Repo.all()
      |> Enum.reject(&MapSet.member?(seen_refs, &1.ticket_ref))

    from_workers =
      Enum.map(worker_rows, fn {w, s} ->
        status =
          cond do
            w.status in [:queued, :starting, :failed] -> w.status
            s && s.status == :ended -> s.end_reason || :ended
            s -> s.status
            true -> w.status
          end

        %{
          ticket_ref: w.ticket_ref,
          title: w.title,
          status: status,
          session_status: s && s.status,
          stage: w.stage,
          pr_number: w.pr_number,
          harness: (s && s.harness) || w.harness || :claude,
          error: w.error,
          project_id: w.project_id,
          domain: w.domain
        }
      end)

    from_orphans =
      Enum.map(orphan_sessions, fn s ->
        %{
          ticket_ref: s.ticket_ref,
          title: s.title,
          status: s.status,
          session_status: s.status,
          stage: nil,
          pr_number: nil,
          harness: s.harness,
          error: nil,
          project_id: s.project_id,
          domain: s.domain
        }
      end)

    Enum.take(from_workers ++ from_orphans, @list_limit)
  end

  defp filter_worker_scope(query, %Project{id: pid} = project, domain) do
    shared_id = Domains.shared_project_id(domain, pid)

    if domain == :personal or project.domain == :work or shared_id == pid do
      where(query, [w, _s, _p], w.project_id == ^pid)
    else
      where(query, false)
    end
  end

  defp filter_worker_scope(query, nil, :personal), do: query

  defp filter_worker_scope(query, nil, :work) do
    where(
      query,
      [w, _s, p],
      (not is_nil(p.id) and p.domain == :work) or (is_nil(p.id) and w.domain == :work)
    )
  end

  defp filter_orphan_worker_session_scope(query, %Project{id: pid} = project, domain) do
    shared_id = Domains.shared_project_id(domain, pid)

    if domain == :personal or project.domain == :work or shared_id == pid do
      where(query, [s, _p], s.project_id == ^pid)
    else
      where(query, false)
    end
  end

  defp filter_orphan_worker_session_scope(query, nil, :personal), do: query

  defp filter_orphan_worker_session_scope(query, nil, :work) do
    where(
      query,
      [s, p],
      (not is_nil(p.id) and p.domain == :work) or (is_nil(p.id) and s.domain == :work)
    )
  end

  ## Active Helpers & Councils

  defp build_helpers(project, thread_id, domain) do
    from(s in Session,
      left_join: parent in Session,
      on: parent.id == s.parent_session_id,
      where: s.kind == :helper and (s.status != :ended or s.council_outcome == :running),
      order_by: [asc: s.inserted_at, asc_nulls_last: s.council_position],
      limit: @list_limit
    )
    |> then(fn q -> if domain == :work, do: where(q, [s], s.domain == :work), else: q end)
    |> filter_helper_scope(project, thread_id)
    |> Repo.all()
    |> Enum.map(fn s ->
      %{
        session_id: s.id,
        label: Helpers.label(s),
        harness: s.harness,
        status: s.status,
        council_id: s.council_id,
        council_topic: s.council_topic,
        council_role: s.council_role,
        title: s.title,
        parent_session_id: s.parent_session_id
      }
    end)
  end

  defp filter_helper_scope(query, %Project{id: pid}, _thread_id),
    do: where(query, [s], s.project_id == ^pid)

  defp filter_helper_scope(query, nil, thread_id) when is_binary(thread_id),
    do: where(query, [_s, parent], parent.thread_id == ^thread_id)

  defp filter_helper_scope(query, nil, nil), do: query

  ## Open Asks / Holds & Conflicts

  defp build_asks(project, domain, now) do
    project_id = project && project.id
    items = project_id |> open_pending_items(domain, now) |> Ontic.Handover.asked_here()
    hold_ids = items |> Enum.map(& &1.refs["hold_id"]) |> Enum.filter(&is_binary/1) |> Enum.uniq()

    holds_by_id =
      if hold_ids == [] do
        %{}
      else
        Repo.all(
          from h in Hold,
            where: h.id in ^hold_ids,
            select: struct(h, [:id, :kind, :ref, :target, :payload, :status])
        )
        |> Map.new(&{&1.id, &1})
      end

    Enum.map(items, fn item ->
      hold_id = item.refs["hold_id"]
      hold = hold_id && holds_by_id[hold_id]

      target =
        case hold do
          %Hold{kind: :question} ->
            hold |> Holds.target_preview() |> Handoff.clean() |> truncate(120)

          %Hold{target: t} when is_binary(t) and t != "" ->
            truncate(t, 120)

          _ ->
            nil
        end

      %{
        kind: item.kind,
        ref: item.refs["hold"],
        target: target,
        status: item.status,
        hold_id: hold_id,
        project_id: item.project_id
      }
    end)
  end

  defp open_pending_items(project_id, domain, now) do
    items =
      from(i in Item, where: i.status == :open and i.inserted_at <= ^now)
      |> then(&if(project_id, do: where(&1, [i], i.project_id == ^project_id), else: &1))
      |> then(fn q ->
        case domain do
          :personal ->
            q

          :work ->
            from i in q, join: p in Project, on: p.id == i.project_id, where: p.domain == :work
        end
      end)
      |> order_by([i], asc: i.inserted_at, asc: i.kind)
      |> limit(@list_limit)
      |> Repo.all()

    fact_ids =
      Enum.flat_map(items, fn %Item{refs: refs} ->
        List.wrap(refs["fact_id"]) ++
          List.wrap(refs["fact_ids"]) ++
          List.wrap(refs["rule_ids"]) ++
          List.wrap(refs["fact_a_id"]) ++ List.wrap(refs["fact_b_id"])
      end)

    seen = Ontic.Context.visible(fact_ids, domain, now)

    Enum.filter(items, fn %Item{refs: refs} ->
      ids =
        List.wrap(refs["fact_id"]) ++
          List.wrap(refs["fact_ids"]) ++
          List.wrap(refs["rule_ids"]) ++
          List.wrap(refs["fact_a_id"]) ++ List.wrap(refs["fact_b_id"])

      Enum.all?(ids, &Map.has_key?(seen, &1))
    end)
  end

  defp build_conflicts(project, domain, now) do
    project_id = project && project.id
    Since.conflicts(from(c in Conflict), project_id, domain, now)
  end

  ## Active Threads

  defp build_active_threads(nil, _thread_id), do: []

  defp build_active_threads(%Project{id: pid}, thread_id) do
    from(t in Thread,
      left_join: s in Session,
      on: s.thread_id == t.id and s.status != :ended,
      where: t.project_id == ^pid and is_nil(t.archived_at),
      order_by: [asc: t.inserted_at, asc_nulls_last: t.title],
      select: {t, s.status}
    )
    |> Repo.all()
    |> Enum.uniq_by(fn {t, _status} -> t.id end)
    |> Enum.reject(fn {t, _status} -> t.id == thread_id end)
    |> Enum.map(fn {t, status} ->
      %{
        id: t.id,
        title: t.title || "Untitled thread",
        harness: t.harness,
        status: status,
        state_label: thread_state(status)
      }
    end)
  end

  defp thread_state(:running), do: "working"
  defp thread_state(:waiting), do: "waiting on #{Ontic.Identity.display_name()}"
  defp thread_state(nil), do: "no live session"
  defp thread_state(_starting_or_idle), do: "idle"

  ## Latest Checkpoint

  defp build_checkpoint(agent, project, thread_id, domain, now) do
    opts = [domain: domain, at: now]

    cond do
      is_binary(thread_id) ->
        Checkpoint.latest_for_thread(thread_id, opts)

      agent != nil ->
        Checkpoint.latest_for_thread({:chat, agent.id}, opts)

      project != nil ->
        Checkpoint.latest_for_project(project.id, opts)

      true ->
        nil
    end
  end

  ## Helpers

  @doc false
  def visibility(domain, now, project \\ nil) do
    %Ontic.Tools.Context{
      shared_project_id: project && Domains.shared_project_id(domain, project.id),
      session: nil,
      agent: nil,
      version: nil,
      turn: nil,
      actor: nil,
      scope: {:agent, domain},
      now: now
    }
  end

  defp newest_first({a, ra}, {b, rb}) do
    case DateTime.compare(a, b) do
      :gt -> true
      :lt -> false
      :eq -> ra <= rb
    end
  end

  defp truncate(text, max) when is_binary(text) do
    trimmed = text |> String.replace(~r/\s+/, " ") |> String.trim()

    if String.length(trimmed) > max do
      String.slice(trimmed, 0, max - 1) <> "…"
    else
      trimmed
    end
  end
end
