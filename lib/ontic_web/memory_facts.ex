defmodule OnticWeb.MemoryFacts do
  @moduledoc """
  The facts and decisions of /memory: which ones a filter lists, page by page, and what the owner
  does with one. `OnticWeb.MemoryLive` reads this machine's with it, and
  `OnticWeb.LinkedMemory` answers a linked machine with it, whose link `only` narrows.
  """
  import Ecto.Query, only: [from: 2, where: 3, order_by: 3, limit: 2, preload: 3, select: 3]
  import Ontic.Repo.Dialect, only: [matches: 2]

  alias Ontic.Ontology
  alias Ontic.Ontology.{Fact, Node, Resolver}
  alias Ontic.Ontology.Sync.Said
  alias Ontic.Projects.Project
  alias Ontic.Repo
  alias OnticWeb.ProjectLive.Facts

  @page_size 50

  @typedoc """
  What to list: `tab` facts or decisions, the words `q`, and the filters as the page's address has
  them. `only` is the one domain of a link, for what such a link may see, and `ids` a query of the
  facts to choose from.
  """
  @type wanted :: %{
          required(:tab) => String.t(),
          required(:q) => String.t(),
          required(:domain) => String.t(),
          required(:project_filter) => String.t(),
          required(:kind_filter) => String.t(),
          required(:review_filter) => String.t(),
          required(:subject_filter) => String.t() | nil,
          optional(:only) => :work | :personal | nil,
          optional(:ids) => Ecto.Query.t(),
          optional(any()) => any()
        }

  @type cursor :: {DateTime.t(), String.t()} | nil

  @type row :: %{
          fact: Fact.t(),
          statement: String.t(),
          superseded: String.t() | nil,
          changed_by: String.t() | nil
        }

  @doc "One page of the facts that `wanted` lists after `cursor`, newest first."
  @spec page(wanted(), cursor(), map()) :: %{rows: [row()], cursor: cursor(), more?: boolean()}
  def page(wanted, cursor, labels) do
    only = wanted[:only]

    fetched =
      wanted
      |> query()
      |> after_cursor(cursor)
      |> order_by([fact: f], desc: f.inserted_at, asc: f.ref)
      |> limit(^(@page_size + 1))
      |> preload([subject: s, object: o], subject: s, object_node: o)
      |> Repo.all()

    more? = length(fetched) > @page_size
    page = Enum.take(fetched, @page_size)
    standing = for fact <- page, Fact.standing?(fact), do: fact.id

    {gone, review, there} =
      Repo.read_many([
        fn -> Ontology.missing_origins_for(Enum.map(page, & &1.id), true) end,
        fn -> Ontology.needs_review_for(standing) end,
        fn -> Said.there(standing) end
      ])

    facts =
      for fact <- page do
        %{
          fact
          | source_gone: fact.id in gone,
            needs_review: fact.id in review,
            there: there[fact.id]
        }
      end

    # A conversation, the agent that changed a fact and the decision that took its place can be
    # of a project that a link for one domain may not see, so there they have no name.
    facts = if only, do: facts, else: Facts.name_conversations(facts)
    changers = if only, do: %{}, else: Facts.changers(facts)

    replacing =
      if wanted.tab == "decisions" and is_nil(only),
        do: facts |> Enum.map(& &1.subject_id) |> Enum.uniq() |> Resolver.replacing(:personal),
        else: %{}

    rows =
      for fact <- facts do
        by = for {name, _ref} <- Map.get(replacing, fact.subject_id, []), do: name

        %{
          fact: fact,
          statement:
            if(wanted.tab == "decisions",
              do: Facts.decision_statement(fact, labels),
              else: Facts.statement(fact, labels)
            ),
          superseded: Facts.superseded_mark(by),
          changed_by: changers[fact.id]
        }
      end

    last = List.last(facts)
    %{rows: rows, cursor: last && {last.inserted_at, last.ref}, more?: more?}
  end

  @doc "How many facts `wanted` lists."
  @spec count(wanted()) :: non_neg_integer()
  def count(wanted), do: wanted |> query() |> Repo.aggregate(:count)

  @doc "The fact `id` with its things, ended or not, when a link for `only` may see it."
  @spec get(String.t(), :work | :personal | nil) :: Fact.t() | nil
  def get(id, only) do
    with {:ok, id} <- Ecto.UUID.cast(id) do
      facts_and_nodes()
      |> seen_by(only)
      |> where([fact: f], f.id == ^id)
      |> preload([subject: s, object: o], subject: s, object_node: o)
      |> Repo.one()
    else
      :error -> nil
    end
  end

  @doc "Those of the facts `ids` that a link for `only` may see."
  @spec seen([String.t()], :work | :personal | nil) :: MapSet.t(String.t())
  def seen(ids, only) do
    facts_and_nodes()
    |> seen_by(only)
    |> where([fact: f], f.id in ^ids)
    |> select([fact: f], f.id)
    |> Repo.all()
    |> MapSet.new()
  end

  ## What the owner does with one

  @doc "Gives `fact` the value `text`. The old value stays in its history."
  @spec correct(Fact.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def correct(%{predicate: "agreement"} = fact, text),
    do: Ontology.revise_agreement(:owner, fact, text)

  def correct(%{object_node_id: nil} = fact, text),
    do: Ontology.correct(:owner, fact.id, %{value: text})

  def correct(%{object_node: old} = fact, name) do
    with {:ok, node} <-
           Ontology.create_node(:owner, %{
             kind: old.kind_key,
             name: name,
             domain: old.domain,
             project_id: old.project_id
           }),
         do: Ontology.correct(:owner, fact.id, %{object_id: node.id})
  end

  @doc "Retires a decision, or retracts another fact as never true."
  @spec retire(Fact.t()) :: {:ok, map()} | {:error, term()}
  def retire(%{predicate: "agreement"} = fact),
    do: Ontology.revise_agreement(:owner, fact, :retire)

  def retire(fact), do: Ontology.retract(:owner, fact.id)

  ## The query

  defp query(wanted) do
    in_scope =
      listed_facts(wanted.review_filter)
      |> seen_by(wanted[:only])
      |> filter_domain(wanted.domain)
      |> filter_project(wanted.project_filter)
      |> filter_ids(wanted[:ids])

    in_scope
    |> then(fn query ->
      if wanted.tab == "decisions",
        do:
          query
          |> where([subject: s], s.kind_key == "decision")
          |> Resolver.without_record(in_scope),
        else: query
    end)
    |> filter_kind(wanted.tab, wanted.kind_filter)
    |> filter_review(wanted.review_filter)
    |> filter_subject(wanted.subject_filter)
    |> filter_search(wanted.q)
  end

  # Facts that were put away are read only when the filter asks for them.
  defp listed_facts("put_away"),
    do: where(facts_and_nodes(), [fact: f], f.end_reason == :put_away)

  defp listed_facts(_review), do: standing_facts()

  defp standing_facts,
    do: where(facts_and_nodes(), [fact: f], is_nil(f.retired_at) and f.status != :replaced)

  defp facts_and_nodes do
    from(f in Fact,
      as: :fact,
      join: s in Node,
      as: :subject,
      on: s.id == f.subject_id,
      left_join: o in Node,
      as: :object,
      on: o.id == f.object_node_id,
      left_join: p in Project,
      as: :project,
      on: p.id == f.project_id,
      where: is_nil(s.retired_at)
    )
  end

  # A link for one domain sees the facts of that domain's projects. A project of the other domain
  # that the owner opened to it stays shut here. A fact without a project stays home, and so does
  # one about a thing of the other domain.
  defp seen_by(query, nil), do: query

  defp seen_by(query, only), do: Ontology.of_domain(query, only)

  defp after_cursor(query, nil), do: query

  defp after_cursor(query, {inserted_at, ref}) do
    where(
      query,
      [fact: f],
      f.inserted_at < ^inserted_at or (f.inserted_at == ^inserted_at and f.ref > ^ref)
    )
  end

  defp filter_domain(query, "work") do
    where(
      query,
      [subject: s, project: p],
      (not is_nil(p.id) and p.domain == :work) or (is_nil(p.id) and s.domain == :work)
    )
  end

  defp filter_domain(query, "personal") do
    where(
      query,
      [subject: s, project: p],
      (not is_nil(p.id) and p.domain == :personal) or (is_nil(p.id) and s.domain == :personal)
    )
  end

  defp filter_domain(query, _other), do: query

  defp filter_project(query, "global"), do: where(query, [fact: f], is_nil(f.project_id))

  defp filter_project(query, id) when is_binary(id) and id != "" do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> where(query, [fact: f], f.project_id == ^uuid)
      :error -> query
    end
  end

  defp filter_project(query, _other), do: query

  defp filter_ids(query, nil), do: query
  defp filter_ids(query, ids), do: where(query, [fact: f], f.id in subquery(ids))

  defp filter_kind(query, "facts", kind) when is_binary(kind) and kind != "",
    do: where(query, [subject: s], s.kind_key == ^kind)

  defp filter_kind(query, _tab, _kind), do: query

  defp filter_review(query, "confirmed"),
    do: where(query, [fact: f], f.review in [:confirmed, :corrected] and f.status != :conflict)

  # Also those that the owner confirmed here and that ended or changed on a linked machine.
  defp filter_review(query, "needs_review") do
    waiting = from w in Ecto.Query.subquery(Said.waiting()), select: w.fact_id

    where(
      query,
      [fact: f],
      f.review == :unreviewed or f.agent_changed == true or f.id in subquery(waiting)
    )
  end

  defp filter_review(query, "conflict"),
    do: where(query, [fact: f], f.status == :conflict)

  defp filter_review(query, _other), do: query

  defp filter_subject(query, nil), do: query

  defp filter_subject(query, id),
    do: where(query, [fact: f], f.subject_id == ^id or f.object_node_id == ^id)

  defp filter_search(query, q) when is_binary(q) do
    trimmed = String.trim(q)

    if trimmed == "" do
      query
    else
      pattern = "%" <> escape_like(trimmed) <> "%"

      where(
        query,
        [fact: f, subject: s, object: o],
        matches(s.name, ^pattern) or matches(o.name, ^pattern) or
          matches(coalesce(f.value_text, ""), ^pattern) or matches(f.predicate, ^pattern) or
          matches(f.ref, ^pattern)
      )
    end
  end

  defp filter_search(query, _q), do: query

  @doc "`text` with the wildcards of a pattern taken literally."
  @spec escape_like(String.t()) :: String.t()
  def escape_like(text),
    do:
      text
      |> String.replace("\\", "\\\\")
      |> String.replace("%", "\\%")
      |> String.replace("_", "\\_")
end
