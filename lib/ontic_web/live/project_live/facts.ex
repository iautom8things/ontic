defmodule OnticWeb.ProjectLive.Facts do
  @moduledoc """
  What the project page reads about a project's facts, within its domain: the review buckets and their counts (ontic.web.project.req.stats_links),
  the review filters (ontic.web.project.req.review_filters), the Overview
  sections (ontic.web.project.req.overview_sections), and a fact's panel
  with its sources, History and Links (ontic.web.project.req.fact_panel).

  A project's facts are the standing ones (neither retired nor replaced)
  that name the project or have its node as subject or object. They fall
  into review buckets: in an open conflict; changed by an agent after the owner
  confirmed or corrected them and not reviewed since; and unreviewed, the
  rest of the unreviewed ones. A fact with a gone source also counts as gone.

  History follows a fact's lineage: the rows of its subject and predicate
  linked to it by a replacement, or by a change that wrote one and updated
  the other (a correction, a replacement, an override, a conflict). Each
  entry names its actor: the owner, the agent, Backfill or Ontic
  (ontic.web.project.req.history_names).
  """
  import Ecto.Query

  alias Ontic.{Agents, Ontology, Projects, Repo, Sources, Stamp}
  alias Ontic.Ledger.Change
  alias Ontic.Ontology.Resolver
  alias Ontic.Ontology.{Conflict, Derivation, Fact, FactSource, Kind, LinkKind, Node, Source}
  alias Ontic.Ontology.Sync.Said
  alias Ontic.Projects.Project
  alias Ontic.Sessions.Session
  alias Ontic.Threads.Thread

  # The session a conversation node stands for, or null.
  @session_sql "CASE WHEN ? = 'conversation' THEN ?->>'session_id' END"

  @reviews ~w(unreviewed conflict changed gone)

  # {id, title, kind keys}, in the order Overview renders them.
  @sections [
    {"people", "People", ~w(person)},
    {"decisions", "Decisions", ~w(decision)},
    {"reference", "Reference", ~w(project domain)},
    {"tickets", "Tickets", ~w(ticket pull_request repo)},
    {"conversations", "Conversations", ~w(conversation meeting slack_channel slack_thread)},
    {"artifacts", "Artifacts", ~w(artifact note)},
    {"agents", "Agents", ~w(agent)}
  ]

  # The section for an approved kind the list above does not name, such as
  # one the owner approved from an agent's propose_kind, by its family.
  @families %{
    people: "people",
    decisions: "reference",
    work: "tickets",
    sources: "conversations",
    artifacts: "artifacts",
    agents: "agents"
  }

  @glyphs %{
    "circle" => :person,
    "diamond" => :decision,
    "square" => :ticket,
    "hexagon" => :artifact,
    "triangle" => :source,
    "capsule" => :note,
    "target" => :project,
    "agent" => :agent
  }

  @doc "The review filters ?review= takes."
  @spec reviews() :: [String.t()]
  def reviews, do: @reviews

  ## Buckets

  @section_start 20
  @section_page 25
  @sources_page 25
  @review_page 50
  @named_sections for {id, _title, keys} <- @sections, key <- keys, into: %{}, do: {key, id}
  @decision_record [
    {"decided_by", "Decided by"},
    {"because", "Because"},
    {"supersedes", "Supersedes"},
    {:superseded_by, "Superseded by"}
  ]
  # A link pointing at a decision is a reference. Only agreements fill Active decisions.
  @reference_sections Map.put(@named_sections, "decision", "reference")

  def section_start, do: @section_start
  def section_page, do: @section_page
  def sources_limit, do: @sources_page
  def review_limit, do: @review_page
  def section_ids, do: Enum.map(@sections, &elem(&1, 0))

  # Keep the three indexed standing-id scans narrow. Either endpoint or
  # its enclosing project can make a statement personal.
  defp in_domain(query, :personal), do: query

  defp in_domain(query, :work) do
    where(
      query,
      [f],
      fragment(
        """
        NOT EXISTS (SELECT 1 FROM projects p WHERE p.id = ? AND p.domain <> 'work')
        AND NOT EXISTS (
          SELECT 1 FROM nodes n LEFT JOIN projects p ON p.id = n.project_id
          WHERE n.id IN (?, ?) AND (n.domain <> 'work' OR p.domain <> 'work')
        )
        """,
        f.project_id,
        f.subject_id,
        f.object_node_id
      )
    )
  end

  # What a link for the domain `only` may see.
  defp seen_by(query, nil), do: query

  defp seen_by(query, only) do
    seen =
      from(f in Fact,
        as: :fact,
        join: s in assoc(f, :subject),
        as: :subject,
        left_join: o in assoc(f, :object_node),
        as: :object,
        select: f.id
      )

    where(query, [f], f.id in subquery(Ontology.of_domain(seen, only)))
  end

  defp standing_ids(%Project{id: id} = project, only) do
    node_ids = Projects.node_ids(project)

    facts =
      from(f in Fact, where: is_nil(f.retired_at) and f.status != :replaced, select: %{id: f.id})
      |> in_domain(project.domain)
      |> seen_by(only)

    subject = where(facts, [f], f.subject_id in ^node_ids)
    object = where(facts, [f], f.object_node_id in ^node_ids)

    facts
    |> where([f], f.project_id == ^id)
    |> union(^subject)
    |> union(^object)
  end

  defp with_standing(query, project, only \\ nil),
    do: with_cte(query, "standing", as: ^standing_ids(project, only))

  defp standing(project, only \\ nil), do: with_standing(standing_facts(), project, only)

  defp standing_facts do
    from f in Fact, as: :fact, join: st in "standing", on: st.id == f.id
  end

  defp standing_needs_review_subquery do
    from d in Derivation,
      join: st in "standing",
      on: st.id == d.derived_fact_id,
      join: p in Fact,
      as: :premise,
      on: p.id == d.premise_fact_id,
      where: is_nil(d.retired_at) and is_nil(d.settled_at),
      where: ^Derivation.fallen(),
      distinct: true,
      select: %{fact_id: d.derived_fact_id}
  end

  defp standing_missing_origins_subquery(true) do
    from fs in FactSource,
      join: st in "standing",
      on: st.id == fs.fact_id,
      join: s in Source,
      on: s.id == fs.source_id,
      where: s.kind != :harness_turn,
      group_by: fs.fact_id,
      having: count(s.id) == count(s.gone_at),
      select: %{fact_id: fs.fact_id}
  end

  defp standing_missing_origins_subquery(false) do
    from fs in FactSource,
      join: st in "standing",
      on: st.id == fs.fact_id,
      join: s in Source,
      on: s.id == fs.source_id,
      join: p in Project,
      on: p.id == s.project_id,
      where: s.kind != :harness_turn and p.domain == :work,
      group_by: fs.fact_id,
      having: count(s.id) == count(s.gone_at),
      select: %{fact_id: fs.fact_id}
  end

  defp bucket(query, "unreviewed", _) do
    from [fact: f] in query,
      left_join: nr in subquery(standing_needs_review_subquery()),
      on: nr.fact_id == f.id,
      where:
        f.review == :unreviewed and not f.agent_changed and f.status != :conflict and
          (f.predicate != "agreement" or
             fragment("?->>'role' IS DISTINCT FROM 'provisional'", f.qualifiers) or
             not is_nil(nr.fact_id))
  end

  defp bucket(query, "conflict", _), do: where(query, [fact: f], f.status == :conflict)

  defp bucket(query, "changed", _),
    do:
      where(
        query,
        [fact: f],
        f.agent_changed and f.review == :unreviewed and f.status != :conflict
      )

  defp bucket(query, "gone", project) do
    from [fact: f] in query,
      join: mg in subquery(standing_missing_origins_subquery(project.domain == :personal)),
      on: mg.fact_id == f.id
  end

  @doc """
  How many of the project's facts sit in each review bucket. `only` is the one domain of a link,
  for what such a link may see.
  """
  @spec stats(Project.t(), :work | :personal | nil) :: %{String.t() => non_neg_integer()}
  def stats(project, only \\ nil) do
    project
    |> standing(only)
    |> join(:left, [fact: f], nr in subquery(standing_needs_review_subquery()),
      on: nr.fact_id == f.id,
      as: :nr
    )
    |> join(
      :left,
      [fact: f],
      mg in subquery(standing_missing_origins_subquery(project.domain == :personal)),
      on: mg.fact_id == f.id,
      as: :mg
    )
    |> select([fact: f, nr: nr, mg: mg], %{
      "total" => count(f.id),
      "unreviewed" =>
        filter(
          count(f.id),
          f.review == :unreviewed and not f.agent_changed and f.status != :conflict and
            (f.predicate != "agreement" or
               fragment("?->>'role' IS DISTINCT FROM 'provisional'", f.qualifiers) or
               not is_nil(nr.fact_id))
        ),
      "conflict" => filter(count(f.id), f.status == :conflict),
      "changed" =>
        filter(count(f.id), f.agent_changed and f.review == :unreviewed and f.status != :conflict),
      "gone" => filter(count(f.id), not is_nil(mg.fact_id))
    })
    |> Repo.one()
  end

  @doc "The query of the ids that `stats/2` counts in the bucket `review`."
  @spec review_ids(Project.t(), String.t(), :work | :personal | nil) :: Ecto.Query.t()
  def review_ids(project, review, only) when review in @reviews,
    do: project |> standing(only) |> bucket(review, project) |> select([fact: f], f.id)

  defp review_query(project, review, source) do
    query = standing(project)
    query = if review in @reviews, do: bucket(query, review, project), else: query

    case source && Ecto.UUID.cast(source) do
      {:ok, id} ->
        from [fact: f] in query,
          join: fs in FactSource,
          on: fs.fact_id == f.id and fs.source_id == ^id,
          join: s in subquery(visible_sources(project)),
          on: s.id == fs.source_id

      nil ->
        query

      :error ->
        where(query, false)
    end
  end

  def review_total(project, review, source),
    do: project |> review_query(review, source) |> Repo.aggregate(:count)

  def review_page(project, review, source, cursor, limit) do
    query = review_query(project, review, source)

    query =
      case cursor do
        nil ->
          query

        {at, ref} ->
          where(
            query,
            [fact: f],
            fragment(
              "(?, ?) > (?, ?)",
              f.inserted_at,
              f.ref,
              type(^at, f.inserted_at),
              type(^ref, f.ref)
            )
          )
      end

    query
    |> order_by([fact: f], asc: f.inserted_at, asc: f.ref)
    |> limit(^limit)
    |> display_facts(project)
    |> Repo.all()
    |> attach_display_flags(project)
  end

  def review_shown(project, review, source, ids) do
    project
    |> review_query(review, source)
    |> where([fact: f], f.id in ^ids)
    |> order_by([fact: f], asc: f.inserted_at, asc: f.ref)
    |> display_facts(project)
    |> Repo.all()
    |> attach_display_flags(project)
  end

  def review_unshown(project, review, source, ids, limit) do
    project
    |> review_query(review, source)
    |> where([fact: f], f.id not in ^ids)
    |> order_by([fact: f], asc: f.inserted_at, asc: f.ref)
    |> limit(^limit)
    |> display_facts(project)
    |> Repo.all()
    |> attach_display_flags(project)
  end

  defp load(query, project) do
    query
    |> order_by([fact: f], asc: f.inserted_at)
    |> preload([:subject, :object_node])
    |> Repo.all()
    |> Ontology.attach_source_gone(project.domain == :personal)
  end

  defp with_item(query, project) do
    node_ids = Projects.node_ids(project)

    from [fact: f] in query,
      join: s in Node,
      as: :subject,
      on: s.id == f.subject_id,
      left_join: o in Node,
      as: :object,
      on: o.id == f.object_node_id,
      join: k in Kind,
      as: :kind,
      on:
        k.key ==
          fragment(
            "CASE WHEN ? THEN ? WHEN ? THEN ? ELSE ? END",
            s.id not in ^node_ids,
            s.kind_key,
            not is_nil(o.id) and o.id not in ^node_ids,
            o.kind_key,
            s.kind_key
          )
  end

  defp section_bucket do
    dynamic(
      [kind: k],
      fragment(
        "coalesce(? ->> ?, ? ->> ?)",
        type(^@reference_sections, :map),
        k.key,
        type(^@families, :map),
        k.family
      )
    )
  end

  defp display_facts(query, project),
    do: query |> with_item(project) |> select_display(project)

  defp attach_display_flags([], _project), do: []

  defp attach_display_flags(rows, project) do
    ids = Enum.map(rows, & &1.id)

    standing_ids =
      for r <- rows,
          is_nil(Map.get(r, :retired_at)) and Map.get(r, :status) != :replaced,
          do: r.id

    {gone, review, ended} =
      Repo.read_many([
        fn -> Ontology.missing_origins_for(ids, project.domain == :personal) end,
        fn -> Ontology.needs_review_for(standing_ids) end,
        fn -> Said.ended(standing_ids) end
      ])

    Enum.map(rows, fn row ->
      row
      |> Map.put(:source_gone, MapSet.member?(gone, row.id))
      |> Map.put(:needs_review, MapSet.member?(review, row.id))
      |> Map.put(:ended_there, ended[row.id])
    end)
  end

  defp select_display(query, _project) do
    from [fact: f, subject: s, object: o, kind: k] in query,
      select: %{
        id: f.id,
        ref: f.ref,
        review: f.review,
        status: f.status,
        retired_at: f.retired_at,
        agent_changed: f.agent_changed,
        inserted_at: f.inserted_at,
        valid_from: f.valid_from,
        predicate: f.predicate,
        value_text: f.value_text,
        value: f.value,
        subject_name: s.name,
        object_name: o.name,
        subject_session: fragment(@session_sql, s.kind_key, s.props),
        object_session: fragment(@session_sql, o.kind_key, o.props),
        kind_key: k.key
      }
  end

  def resolve_sections(sections, projection) do
    attention = Enum.map(projection.attention, &decision_row/1)
    active = Enum.map(Enum.take(projection.current, 5), &decision_row/1)

    refs = Map.new(sections, &{&1.id, &1.facts})

    for {id, title, rows} <- [
          {"attention", "Needs attention", attention},
          {"tickets", "Working now", refs["tickets"] || []},
          {"decisions", "Active decisions", active},
          {"reference", "Reference", refs["reference"] || []},
          {"people", "People & machines", refs["people"] || []},
          {"agents", "Agents", refs["agents"] || []},
          {"artifacts", "Artifacts", refs["artifacts"] || []},
          {"conversations", "Conversations", refs["conversations"] || []}
        ],
        rows != [],
        do: %{id: id, title: title, facts: rows}
  end

  @doc "The line under a decision's row: what needs attention, or what superseded it."
  def decision_mark(f), do: Resolver.reason(f) || superseded_mark(f.superseded_by)

  @doc "What superseded a decision, from the names of its replacements, or nil."
  def superseded_mark(names) do
    if by = Resolver.superseded_words(names), do: "Superseded by #{by}"
  end

  defp decision_row(f) do
    Map.merge(Map.from_struct(f), %{
      subject_name: f.subject.name,
      object_name: f.object_node && f.object_node.name,
      subject_session: nil,
      object_session: nil,
      kind_key: f.subject.kind_key,
      section: :agreement,
      reason: decision_mark(f),
      compact: f.predicate == "status" and f.value_text in ["active", "accepted", "decided"]
    })
  end

  defp references(query, project, attention_ids) do
    query
    |> with_item(project)
    |> Resolver.reference_rows(project)
    |> where([fact: f], f.id not in ^attention_ids)
  end

  def section_counts(project, attention_ids) do
    bucket = section_bucket()

    project
    |> standing()
    |> references(project, attention_ids)
    |> group_by(fragment("1"))
    |> select(^%{section: bucket})
    |> select_merge([fact: f], %{count: count(f.id)})
    |> Repo.all()
    |> Map.new(&{&1.section, &1.count})
  end

  def overview_rows(project, limits, attention_ids) do
    bucket = section_bucket()
    order = [desc: dynamic([fact: f], f.inserted_at), desc: dynamic([fact: f], f.ref)]

    ranked =
      standing_facts()
      |> references(project, attention_ids)
      |> select([fact: f], %{
        id: f.id,
        place: over(row_number(), :section)
      })
      |> select_merge(^%{section: bucket})
      |> windows([fact: f],
        section: [partition_by: ^bucket, order_by: ^order]
      )

    rows =
      from(r in subquery(ranked),
        where:
          r.place <=
            coalesce(
              type(fragment("(? ->> ?)", type(^limits, :map), r.section), :integer),
              ^@section_start
            ),
        select: %{id: r.id, section: r.section}
      )
      |> display_ranked(project)
      |> Repo.all()
      |> attach_display_flags(project)
      |> Enum.group_by(& &1.section)

    for {id, title, _keys} <- @sections,
        facts = Map.get(rows, id, []),
        facts != [],
        do: %{id: id, title: title, facts: facts}
  end

  defp display_ranked(ranked, project) do
    from(f in Fact,
      as: :fact,
      join: r in subquery(ranked),
      as: :rank,
      on: r.id == f.id,
      order_by: [desc: f.inserted_at, desc: f.ref]
    )
    |> with_standing(project)
    |> display_facts(project)
    |> select_merge([rank: r], %{section: r.section})
  end

  def section_more(project, section, {at, ref}, attention_ids) do
    match = dynamic(fragment("? = ?", ^section_bucket(), type(^section, :string)))

    project
    |> standing()
    |> references(project, attention_ids)
    |> where(^match)
    |> where(
      [fact: f],
      fragment(
        "(?, ?) < (?, ?)",
        f.inserted_at,
        f.ref,
        type(^at, f.inserted_at),
        type(^ref, f.ref)
      )
    )
    |> order_by([fact: f], desc: f.inserted_at, desc: f.ref)
    |> limit(^@section_page)
    |> select_display(project)
    |> Repo.all()
    |> Ontology.attach_source_gone(project.domain == :personal)
  end

  @doc "Sources visible to this project, including citations owned by another visible project."
  def visible_sources(%Project{domain: domain}), do: Ontology.visible_sources(domain)

  defp seen_sources(sources, nil), do: sources

  defp seen_sources(sources, reach) do
    {only, opened} =
      case reach do
        {:opened, only} -> {only, Map.keys(Projects.Shared.with_link(only).projects)}
        only -> {only, []}
      end

    its = from p in Project, where: p.domain == ^only or p.id in ^opened, select: p.id

    # The file or link of an artifact that a closed project made too stays here.
    kept =
      from fs in FactSource,
        join: f in Fact,
        on: f.id == fs.fact_id,
        where: f.subject_id in subquery(Ontic.Artifacts.made_outside(its)),
        select: fs.source_id

    from s in sources,
      where: s.project_id in subquery(its),
      where: s.project_id not in ^opened or s.kind != :artifact or s.id not in subquery(kept)
  end

  @doc "Those of the sources `ids` that a link which reads by `reach` may know of."
  @spec seen_source_ids([String.t()], OnticWeb.Peer.Scope.reach()) :: [String.t()]
  def seen_source_ids(ids, reach) do
    sources = from s in Source, where: s.id in ^ids
    Repo.all(from s in seen_sources(sources, reach), select: s.id)
  end

  @doc """
  One page of the project's sources after `cursor`, each with how many facts cite it. `only` is the
  one domain of a link, which gets no source of a project of the other domain.
  """
  def sources_page(project, cursor, limit \\ @sources_page, only \\ nil) do
    counts =
      from fs in FactSource,
        join: st in "standing",
        on: st.id == fs.fact_id,
        group_by: fs.source_id,
        select: %{id: fs.source_id, count: count(fs.fact_id)}

    own = from s in Source, where: s.project_id == ^project.id, select: %{id: s.id}
    ids = from(c in "source_counts", select: %{id: c.id}) |> union(^own)

    sources =
      from s in seen_sources(visible_sources(project), only),
        join: ids in "source_ids",
        on: ids.id == s.id,
        left_join: c in "source_counts",
        on: c.id == s.id,
        where: s.kind != :harness_turn,
        select: %{id: s.id, count: coalesce(c.count, 0), total: over(count(s.id))}

    query =
      from s in Source,
        join: page in subquery(sources),
        on: page.id == s.id,
        order_by: [asc: s.inserted_at, asc: s.kind, asc: s.locator_key],
        limit: ^limit,
        select: %{source: s, count: page.count, total: page.total}

    query =
      case cursor do
        nil ->
          query

        {at, kind, key} ->
          where(
            query,
            [s],
            fragment(
              "(?, ?, ?) > (?, ?, ?)",
              s.inserted_at,
              s.kind,
              s.locator_key,
              type(^at, s.inserted_at),
              type(^kind, s.kind),
              type(^key, s.locator_key)
            )
          )
      end

    query
    |> with_standing(project)
    |> with_cte("source_counts", as: ^counts)
    |> with_cte("source_ids", as: ^ids)
    |> Repo.all()
  end

  @doc """
  `facts` (display rows, facts with their nodes loaded, or neighbor links)
  with each session's conversation named as the owner knows it: its thread's
  title, else the agent and when it started. The stored name holds a UTC
  stamp and the session's id, which tell the nodes apart and never reach
  them (ontic.web.project.req.conversation_names).
  """
  @spec name_conversations([map()]) :: [map()]
  def name_conversations(facts) do
    case facts |> Enum.flat_map(&session_ids/1) |> conversation_names() do
      names when names == %{} -> facts
      names -> Enum.map(facts, &renamed(&1, names))
    end
  end

  defp session_ids(%Fact{subject: subject, object_node: object}),
    do: [session_id(subject), session_id(object)]

  defp session_ids(%{node: %Node{} = node}), do: [session_id(node)]
  defp session_ids(%{subject_session: subject, object_session: object}), do: [subject, object]
  defp session_ids(_fold), do: []

  defp session_id(%Node{kind_key: "conversation", props: %{"session_id" => id}}), do: id
  defp session_id(_node), do: nil

  defp conversation_names(ids) do
    ids = for id <- Enum.uniq(ids), {:ok, id} <- [Ecto.UUID.cast(id)], do: id

    if ids == [] do
      %{}
    else
      from(s in Session,
        join: a in Agents.Agent,
        on: a.id == s.agent_id,
        left_join: t in Thread,
        on: t.id == s.thread_id,
        where: s.id in ^ids,
        select: {s.id, t.title, a.name, coalesce(s.started_at, s.inserted_at)}
      )
      |> Repo.all()
      |> Map.new(fn {id, title, agent, at} -> {id, title || "#{agent}, #{Stamp.stamp(at)}"} end)
    end
  end

  defp renamed(%Fact{} = fact, names),
    do: %{fact | subject: named(fact.subject, names), object_node: named(fact.object_node, names)}

  defp renamed(%{node: %Node{} = node} = link, names), do: %{link | node: named(node, names)}

  defp renamed(%{subject_session: subject, object_session: object} = row, names) do
    %{
      row
      | subject_name: names[subject] || row.subject_name,
        object_name: names[object] || row.object_name
    }
  end

  defp renamed(fold, _names), do: fold

  defp named(%Node{} = node, names), do: %{node | name: names[session_id(node)] || node.name}
  defp named(node, _names), do: node

  def decision_statement(
        %Fact{predicate: "agreement", subject: %{kind_key: "decision", name: name}} = fact,
        _labels
      )
      when is_binary(name) do
    format_decision_agreement(name, value(fact))
  end

  def decision_statement(
        %Fact{predicate: "note", subject: %{kind_key: "decision"} = subject} = fact,
        _labels
      ),
      do: subject.name <> ". " <> value(fact)

  def decision_statement(fact, labels), do: statement(fact, labels)

  def row_statement(
        %{kind_key: "decision", predicate: "agreement", subject_name: name} = fact,
        _labels
      )
      when is_binary(name) and is_binary(fact.value_text) do
    format_decision_agreement(name, fact.value_text)
  end

  def row_statement(%{predicate: "agreement"} = fact, _labels), do: fact.value_text

  def row_statement(%{section: :agreement, predicate: "note"} = fact, _labels)
      when is_binary(fact.value_text),
      do: fact.subject_name <> ". " <> fact.value_text

  def row_statement(fact, labels) do
    label = Map.get(labels, fact.predicate, String.replace(fact.predicate, "_", " "))

    cond do
      fact.object_name -> "#{fact.subject_name} #{label} #{fact.object_name}"
      is_binary(fact.value_text) -> "#{fact.subject_name} #{label}: #{fact.value_text}"
      true -> "#{fact.subject_name} #{label}: #{fact.value}"
    end
  end

  defp format_decision_agreement(name, val) do
    topic = String.trim(name)

    if topic == "" or topic == val or
         String.contains?(String.downcase(val), String.downcase(topic)) do
      val
    else
      topic <> " · " <> val
    end
  end

  ## Overview

  @doc """
  The Overview: `%{sections: [%{id:, title:, facts: [...]}], sources: [...]}`.
  A section holds the facts whose item (the node other than the project's)
  has one of its kinds, or, for a kind no section names, a kind of the
  section's family (`Ontic.Ontology.Kind`'s family). A section with no facts
  is left out. Sources lists each source the project's facts cite, or that
  belongs to the project, with how many of those facts cite it.
  """
  @spec overview(Project.t()) :: map()
  def overview(project) do
    facts = project |> standing() |> load(project)
    section_of = section_of()
    by_section = Enum.group_by(facts, &section_of.(item(&1, project).kind_key))

    sections =
      for {id, title, _kinds} <- @sections,
          facts = Map.get(by_section, id, []),
          facts != [],
          do: %{id: id, title: title, facts: Enum.sort_by(facts, & &1.inserted_at, DateTime)}

    %{sections: sections, sources: sources(project), count: length(facts)}
  end

  # The section id for a kind key: the section that names it, else its
  # family's section, else nil.
  defp section_of do
    named = for {id, _title, kinds} <- @sections, kind <- kinds, into: %{}, do: {kind, id}
    families = Map.new(Ontology.kinds(), &{&1.key, Map.get(@families, &1.family)})
    fn key -> Map.get(named, key) || Map.get(families, key) end
  end

  @doc """
  The node a fact is about for its project: the one that is neither the
  project's own node nor its repo node.
  """
  @spec item(Fact.t(), Project.t()) :: Node.t()
  def item(%Fact{subject: subject, object_node: object}, %Project{} = project) do
    node_ids = Projects.node_ids(project)

    cond do
      subject.id not in node_ids -> subject
      match?(%Node{}, object) and object.id not in node_ids -> object
      true -> subject
    end
  end

  defp sources(project) do
    counts =
      from(fs in FactSource,
        join: f in subquery(project |> standing() |> select([fact: f], %{id: f.id})),
        on: f.id == fs.fact_id,
        group_by: fs.source_id,
        select: {fs.source_id, count(fs.fact_id, :distinct)}
      )
      |> Repo.all()
      |> Map.new()

    ids = Map.keys(counts)

    from(s in visible_sources(project),
      where: (s.id in ^ids or s.project_id == ^project.id) and s.kind != :harness_turn,
      order_by: [asc: s.inserted_at]
    )
    |> Repo.all()
    |> Enum.map(&%{source: &1, count: Map.get(counts, &1.id, 0)})
  end

  ## Labels

  @doc "The glyph kinds by kind key, for the kind glyph component."
  @spec glyphs() :: %{String.t() => atom()}
  def glyphs do
    Map.new(Ontology.kinds(), fn %Kind{key: key, glyph: glyph} ->
      {key, Map.get(@glyphs, glyph, :note)}
    end)
  end

  @doc "Link kind labels by key."
  @spec labels() :: %{String.t() => String.t()}
  def labels, do: Map.new(Ontology.link_kinds(), fn %LinkKind{key: k, label: l} -> {k, l} end)

  @brief 8

  @doc "The first facts of a repo's sheet as sentences, and how many more there are."
  @spec brief([Fact.t()]) :: %{
          facts: [%{ref: String.t(), statement: String.t()}],
          more: non_neg_integer()
        }
  def brief([]), do: %{facts: [], more: 0}

  def brief(facts) do
    labels = labels()

    %{
      facts:
        for f <- Enum.take(facts, @brief) do
          named = %{
            predicate: f.predicate,
            subject_name: f.subject.name,
            object_name: f.object_node && f.object_node.name,
            value_text: f.value_text,
            value: f.value
          }

          %{ref: f.ref, statement: row_statement(named, labels)}
        end,
      more: max(length(facts) - @brief, 0)
    }
  end

  @doc "The fact's value as text: its object's name or its value."
  @spec value(Fact.t()) :: String.t()
  def value(%Fact{object_node: %Node{name: name}}), do: name
  def value(%Fact{value_text: text}) when is_binary(text), do: text
  def value(%Fact{value: value}), do: to_string(value)

  @doc "The fact as one sentence: subject, predicate and object or value."
  @spec statement(Fact.t(), map()) :: String.t()
  def statement(%Fact{predicate: "agreement"} = fact, _labels), do: value(fact)

  def statement(%Fact{} = fact, labels) do
    label = Map.get(labels, fact.predicate, String.replace(fact.predicate, "_", " "))

    case fact do
      %Fact{object_node: %Node{}} -> "#{fact.subject.name} #{label} #{value(fact)}"
      _value -> "#{fact.subject.name} #{label}: #{value(fact)}"
    end
  end

  @doc """
  How a source reads in a row or a chip, such as 'bw-7q2 comments'. Every
  place that shows one puts its day beside it, so a Slack source reads
  '#support-triage, Oct 18' (ontic.web.project.req.source_names). A Slack
  source reads its title, the channel's name from the approved list, else
  the channel's name when its locator holds one, else 'Direct message' for
  a DM, else 'Slack message' or 'Slack thread'. It never shows a Slack id.
  """
  @spec source_label(Source.t()) :: String.t()
  def source_label(%Source{kind: kind, title: title, locator: locator})
      when kind in [:slack_message, :slack_thread] do
    channel = to_string((locator || %{})["channel"] || "")

    cond do
      named?(title) -> title
      named?(channel) -> channel
      Sources.dm_id?(channel) -> "Direct message"
      kind == :slack_thread -> "Slack thread"
      true -> "Slack message"
    end
  end

  def source_label(%Source{title: title}) when is_binary(title) and title != "", do: title

  def source_label(%Source{kind: kind, locator: locator}) do
    l = fn key -> to_string((locator || %{})[key] || "") end

    case kind do
      :bw_ticket -> "#{l.("ticket")} comments"
      :jira_issue -> l.("key")
      :jira_comment -> "#{l.("key")} comment"
      :upload -> "Upload"
      :artifact -> Path.basename(l.("path"))
      :harness_turn -> "Conversation, turn #{l.("turn")}"
      :archive_turn -> "Archived conversation"
      :manual -> "Added by hand"
      _ -> Source.label(kind)
    end
  end

  # A name a label may show: present and holding no Slack id.
  defp named?(text),
    do: is_binary(text) and String.trim(text) != "" and not Sources.slack_id?(text)

  @doc """
  A source's label and its day, such as '#support-triage, Oct 18', for a
  place that shows no day of its own.
  """
  @spec dated_label(Source.t()) :: String.t()
  def dated_label(%Source{} = source),
    do: "#{source_label(source)}, #{OnticWeb.ProjectComponents.day(source_at(source))}"

  # How a label with no name of its own reads inside a sentence.
  @in_sentence %{
    "Direct message" => "from a direct message",
    "Slack message" => "from a Slack message",
    "Slack thread" => "from a Slack thread",
    "Git commit" => "from a Git commit",
    "Git file" => "from a Git file",
    "GitHub review" => "from a GitHub review",
    "GitHub pull request" => "from a GitHub pull request",
    "Truth snapshot" => "from a truth snapshot",
    "Upload" => "from an upload",
    "Archived conversation" => "from an archived conversation",
    "Added by hand" => "added by hand"
  }

  @doc """
  A source and its day as they end a sentence, such as '5 facts from
  #support-triage, Oct 18'. A name stays as written; a label with no name of
  its own goes lower case with its article: 'from a direct message, Oct 29'.
  """
  @spec sentence_label(Source.t()) :: String.t()
  def sentence_label(%Source{} = source) do
    label = source_label(source)
    phrase = Map.get(@in_sentence, label, "from " <> label)
    "#{phrase}, #{OnticWeb.ProjectComponents.day(source_at(source))}"
  end

  @doc "When a source was seen: its observed time, else when it was recorded."
  @spec source_at(Source.t()) :: DateTime.t()
  def source_at(%Source{observed_at: %DateTime{} = at}), do: at
  def source_at(%Source{inserted_at: at}), do: at

  ## The panel

  @doc """
  A fact's panel by ref: `{:ok, panel}` with the fact, its sources, what
  replaced it, its open conflict, the current value of a retired fact, the
  agent that changed it, its History and its Links, and for a decision its
  `record` of who decided, why, what it supersedes and what superseded it, or
  `:error` for a ref no fact holds. The fact's subject and object carry their read-time state
  (`Ontic.Ontology.with_live/2`): a pull request's live GitHub state and a
  person's linked accounts.
  """
  @spec panel(String.t(), atom()) :: {:ok, map()} | :error
  def panel(ref, domain) do
    opts = [as: {:agent, domain}]

    case Ontology.project_explain(ref, domain) do
      {:ok, explained} ->
        fact = explained.fact

        {:ok,
         Map.merge(explained, %{
           fact: Ontology.with_live(fact, opts),
           now: visible_successor(fact, domain),
           changed_by: changed_by(fact),
           neighbors: Ontology.neighbors(fact.subject_id, opts),
           record: decision_record(fact.subject, domain)
         })}

      {:error, _} ->
        :error
    end
  end

  # Who decided, why, what the decision replaced and what replaced it:
  # `{label, [{value, ref}]}` for each one the ontology holds.
  defp decision_record(%Node{kind_key: "decision", id: id}, domain) do
    facts =
      id
      |> Ontology.facts_for(as: {:agent, domain})
      |> Enum.filter(&(&1.subject_id == id and Fact.standing?(&1)))
      |> Enum.reverse()
      |> Enum.group_by(& &1.predicate, &{value(&1), &1.ref})

    facts = Map.merge(facts, %{superseded_by: Resolver.replacing([id], domain)[id]})

    for {predicate, label} <- @decision_record, values = facts[predicate], do: {label, values}
  end

  defp decision_record(_subject, _domain), do: []

  @doc "A decision's record with a link to each fact in it but the `open` one."
  def record_links(record, open, href) do
    for {label, values} <- record do
      {label, for({value, ref} <- values, do: {value, if(ref != open, do: href.(ref))})}
    end
  end

  @doc """
  The links a panel lists: all but the `open` fact and an incoming
  supersedes, which the record tells as "Superseded by".
  """
  def other_links(neighbors, open) do
    Enum.reject(
      neighbors,
      &(Map.get(&1, :ref) == open or match?(%{predicate: "supersedes", direction: :in}, &1))
    )
  end

  defp visible_successor(fact, domain) do
    if next = now_value(fact) do
      Repo.one(
        from [fact: f, subject: s, object: o] in Ontology.project_history_query(domain),
          where: f.id == ^next.id,
          preload: [subject: s, object_node: o]
      )
    end
  end

  @doc """
  The standing fact that holds a retired fact's value now, or nil. It is the
  fact the retiring change wrote beside the retired one (the new or
  confirmed row of a correction, or the row an Undo put back), followed
  while that one was retired or replaced since. A fact that only shares the
  subject and predicate never counts, so a many-valued predicate such as
  note never points at an unrelated fact.
  """
  @spec now_value(Fact.t()) :: Fact.t() | nil
  def now_value(%Fact{retired_at: nil}), do: nil
  # A retracted value was never true, a merged link went with its node, and a
  # fact put away only left what agents read: nothing took their place.
  def now_value(%Fact{end_reason: reason}) when reason in [:retracted, :merged, :put_away],
    do: nil

  def now_value(%Fact{} = fact), do: fact |> successor() |> standing_from(MapSet.new([fact.id]))

  defp standing_from(nil, _seen), do: nil

  defp standing_from(%Fact{id: id} = fact, seen) do
    cond do
      MapSet.member?(seen, id) -> nil
      Fact.standing?(fact) -> Repo.preload(fact, [:subject, :object_node])
      true -> fact |> next_of() |> standing_from(MapSet.put(seen, id))
    end
  end

  defp next_of(%Fact{retired_at: %DateTime{}} = fact), do: successor(fact)
  defp next_of(%Fact{replaced_by_id: by}) when is_binary(by), do: Repo.get(Fact, by)
  defp next_of(_fact), do: nil

  # The fact of the same subject and predicate that the retiring change
  # wrote. The retiring write is the last one that found the row live.
  defp successor(%Fact{id: id} = fact) do
    retiring =
      Repo.one(
        from r in "change_rows",
          where:
            r.table_name == "facts" and r.row_id == ^id and r.op == "UPDATE" and
              fragment("?->>'retired_at' IS NULL", r.old),
          order_by: [desc: r.at],
          limit: 1,
          select: type(r.change_id, Ecto.UUID)
      )

    written =
      if retiring,
        do:
          Repo.all(
            from r in "change_rows",
              where:
                r.change_id == type(^retiring, Ecto.UUID) and r.table_name == "facts" and
                  r.row_id != ^id,
              select: r.row_id
          ),
        else: []

    from(f in Fact,
      where:
        f.id in ^written and f.subject_id == ^fact.subject_id and f.predicate == ^fact.predicate,
      order_by: [asc: f.inserted_at]
    )
    |> Repo.all()
    |> Enum.sort_by(&(not Fact.standing?(&1)))
    |> List.first()
  end

  @doc "The name of the agent whose change made an agent-changed fact, or nil."
  @spec changed_by(Fact.t()) :: String.t() | nil
  def changed_by(%Fact{} = fact),
    do: with(%Change{} = change <- agent_change(fact), do: who(change))

  @doc "The change that made an agent-changed fact, or nil."
  @spec agent_change(Fact.t()) :: Change.t() | nil
  def agent_change(%Fact{predicate: "agreement", qualifiers: %{"role" => "delegated"}, id: id}),
    do: written(id)

  def agent_change(%Fact{agent_changed: true, id: id}), do: written(id)
  def agent_change(_fact), do: nil

  defp written(id) do
    Repo.one(
      from r in "change_rows",
        join: c in Change,
        on: c.id == r.change_id,
        where: r.table_name == "facts" and r.row_id == ^id and r.op == "INSERT",
        limit: 1,
        select: c
    )
  end

  @doc "The change that last wrote the fact's row, for its toast's Undo."
  @spec last_change(String.t()) :: String.t() | nil
  def last_change(fact_id) do
    Repo.one(
      from r in "change_rows",
        where: r.table_name == "facts" and r.row_id == ^fact_id,
        order_by: [desc: r.at],
        limit: 1,
        select: type(r.change_id, Ecto.UUID)
    )
  end

  @doc "How a change's actor reads: You, the agent's name and its other machine, Backfill or Ontic."
  @spec who(Change.t()) :: String.t()
  def who(%Change{actor_kind: :owner}), do: "You"
  def who(%Change{actor_kind: :backfill}), do: "Backfill"
  def who(%Change{actor_kind: :system}), do: "Ontic"
  def who(%Change{actor_kind: :remote_agent, actor_id: id}), do: Change.remote_agent(id)

  def who(%Change{actor_kind: :agent, actor_id: id}) do
    case Agents.get(id) do
      %{name: name} -> name
      nil -> "An agent"
    end
  end

  ## History

  @doc """
  Every change to a fact's lineage, oldest first: `%{at:, who:, what:,
  change_id:}`.
  """
  @spec history(Fact.t(), atom()) :: [map()]
  def history(%Fact{} = fact, domain \\ :work) do
    rows =
      Repo.all(
        from [fact: f, object: o] in Ontology.project_history_query(domain),
          where: f.subject_id == ^fact.subject_id and f.predicate == ^fact.predicate,
          preload: [object_node: o]
      )

    by_id = rows |> name_conversations() |> Map.new(&{&1.id, &1})

    writes =
      Repo.all(
        from r in "change_rows",
          where: r.table_name == "facts" and r.row_id in ^Map.keys(by_id),
          order_by: [asc: r.at],
          select: %{
            change_id: type(r.change_id, Ecto.UUID),
            row_id: r.row_id,
            op: r.op,
            old: type(r.old, :map)
          }
      )

    writes = with_after(writes, by_id)
    lineage = lineage(fact.id, rows, writes)
    writes = Enum.filter(writes, &(&1.row_id in lineage))
    change_ids = writes |> Enum.map(& &1.change_id) |> Enum.uniq()

    changes =
      Repo.all(
        from c in Change,
          where: c.id in ^change_ids,
          order_by: [asc: c.at]
      )

    names = Agents.actor_names(changes)
    grouped = Enum.group_by(writes, & &1.change_id)

    changes
    |> Enum.map_reduce(%{}, fn change, said ->
      what = what(change, Map.fetch!(grouped, change.id), by_id, said)

      {%{at: change.at, who: actor_name(change, names), what: what, change_id: change.id},
       Map.put(said, change.id, what)}
    end)
    |> elem(0)
  end

  # The rows joined to the fact by a replacement or by a change that wrote
  # one row and updated the other.
  defp lineage(fact_id, rows, writes) do
    graph =
      Enum.reduce(rows, %{}, fn
        %Fact{id: id, replaced_by_id: by}, graph when is_binary(by) -> connect(graph, id, by)
        _, graph -> graph
      end)

    graph =
      writes
      |> Enum.group_by(& &1.change_id)
      |> Enum.reduce(graph, fn {change, ws}, graph ->
        updates = for %{op: "UPDATE", row_id: id} <- ws, do: id
        inserts = for %{op: "INSERT", row_id: id} <- ws, do: id
        status = for write <- ws, status_changed?(write), do: write.row_id

        graph =
          if updates != [] and inserts != [],
            do: hub(graph, {change, :write}, updates ++ inserts),
            else: graph

        hub(graph, {change, :status}, status)
      end)

    walk([fact_id], graph, MapSet.new())
  end

  defp hub(graph, key, [_first, _second | _] = ids),
    do: Enum.reduce(ids, graph, &connect(&2, &1, key))

  defp hub(graph, _key, _ids), do: graph

  defp connect(graph, a, b), do: graph |> link(a, b) |> link(b, a)

  defp actor_name(%Change{actor_kind: :agent, actor_id: ref}, names),
    do: Map.get(names, ref, "An agent")

  defp actor_name(change, _name), do: who(change)

  defp status_changed?(%{op: "UPDATE", old: old, after: after_}),
    do: old["status"] != after_["status"]

  defp status_changed?(_write), do: false

  defp link(graph, a, b), do: Map.update(graph, a, [b], &[b | &1])

  defp walk([], _graph, seen), do: seen

  defp walk([id | rest], graph, seen) do
    if id in seen,
      do: walk(rest, graph, seen),
      else: walk(Map.get(graph, id, []) ++ rest, graph, MapSet.put(seen, id))
  end

  # Each write with the row's status, review and retired_at after it: the
  # old values of the row's next write, or the row as it is now.
  defp with_after(writes, by_id) do
    writes
    |> Enum.group_by(& &1.row_id)
    |> Enum.flat_map(fn {row_id, ws} ->
      nexts = Enum.map(tl(ws), & &1.old) ++ [current(Map.get(by_id, row_id))]
      Enum.zip_with(ws, nexts, &Map.put(&1, :after, &2))
    end)
  end

  defp current(nil), do: %{}

  defp current(%Fact{} = f) do
    %{
      "status" => to_string(f.status),
      "review" => to_string(f.review),
      "retired_at" => f.retired_at && DateTime.to_iso8601(f.retired_at)
    }
  end

  defp what(%Change{undoes_change_id: undone} = change, writes, by_id, said)
       when is_binary(undone) do
    case said[undone] do
      nil -> what(%{change | undoes_change_id: nil}, writes, by_id, said)
      text -> "Undid: " <> text
    end
  end

  defp what(_change, writes, by_id, _said) do
    v = fn write -> by_id |> Map.fetch!(write.row_id) |> value() end
    inserted = Enum.filter(writes, &(&1.op == "INSERT"))
    updated = Enum.filter(writes, &(&1.op == "UPDATE"))

    became = fn field, value ->
      Enum.find(updated, &(&1.old[field] != value and &1.after[field] == value))
    end

    corrected = became.("review", "corrected")
    overridden = became.("review", "overridden")
    replaced = became.("status", "replaced")
    conflicted = became.("status", "conflict")
    confirmed = became.("review", "confirmed")

    restored =
      Enum.find(updated, &(&1.old["status"] == "replaced" and &1.after["status"] != "replaced"))

    resolved =
      Enum.find(updated, &(&1.old["status"] == "conflict" and &1.after["status"] == "current"))

    added = List.first(inserted)

    cond do
      corrected && (added || confirmed) ->
        "Corrected #{v.(corrected)} to #{v.(added || confirmed)}"

      corrected ->
        "Corrected #{v.(corrected)}"

      overridden && restored ->
        "Overrode #{v.(overridden)}. #{v.(restored)} is current again"

      overridden ->
        "Overrode #{v.(overridden)}"

      added && replaced ->
        "Replaced #{v.(replaced)} with #{v.(added)}"

      added && conflicted ->
        "Added #{v.(added)}, which conflicts with #{v.(conflicted)}"

      conflicted ->
        "Conflict opened"

      added ->
        "Added #{v.(added)}"

      confirmed ->
        "Confirmed #{v.(confirmed)}"

      resolved ->
        "Resolved the conflict, keeping #{v.(resolved)}"

      true ->
        # The ledger reason may name a value outside this project's domain.
        "Changed"
    end
  end

  @doc """
  The sources each fact cites as `dated_label/1` reads them, each label
  once, harness turns left out, by fact id.
  """
  @spec cited_by([String.t()], Project.t()) :: %{String.t() => [String.t()]}
  def cited_by([], _project), do: %{}

  def cited_by(fact_ids, project) do
    from(s in visible_sources(project),
      join: fs in FactSource,
      on: s.id == fs.source_id,
      where: fs.fact_id in ^fact_ids and s.kind != :harness_turn,
      order_by: [asc: fs.inserted_at],
      select: {fs.fact_id, s}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0), &dated_label(elem(&1, 1)))
    |> Map.new(fn {fact_id, labels} -> {fact_id, Enum.uniq(labels)} end)
  end

  ## Conflicts

  @doc "Whether the fact is in an open conflict."
  @spec conflict?(Fact.t()) :: boolean()
  def conflict?(%Fact{id: id}) do
    Repo.exists?(
      from c in Conflict, where: c.status == :open and (c.fact_a_id == ^id or c.fact_b_id == ^id)
    )
  end

  @doc "The agents that changed each of `facts`, by fact id."
  @spec changers([Fact.t()]) :: %{String.t() => String.t()}
  def changers(facts) do
    ids = for %{agent_changed: true, id: id} <- facts, do: id
    changer_names(ids)
  end

  defp changer_names([]), do: %{}

  defp changer_names(ids) do
    rows =
      Repo.all(
        from r in "change_rows",
          join: c in Change,
          on: c.id == r.change_id,
          where: r.table_name == "facts" and r.row_id in ^ids and r.op == "INSERT",
          select: {r.row_id, struct(c, [:actor_kind, :actor_id])}
      )

    names = Agents.actor_names(Enum.map(rows, &elem(&1, 1)))
    Map.new(rows, fn {id, change} -> {id, actor_name(change, names)} end)
  end
end
