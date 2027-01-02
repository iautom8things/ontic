defmodule Ontic.Ontology.Resolver do
  @moduledoc """
  Classifies already authorized facts. Legacy notes describe agreements but
  never grant permissions. The ledger keeps every supporting and activity row.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [starts_with: 2]
  alias Ontic.{Ontology, Projects, Repo}
  alias Ontic.Compat.LegacyOwner
  alias Ontic.Ontology.{Derivation, Fact}
  alias Ontic.Ontology.Sync.Said

  def rules(nil, _), do: []

  def rules(project_id, domain) do
    now = DateTime.utc_now()

    Repo.all(
      from [fact: f, subject: n] in Ontology.project_history_query(domain),
        where: n.kind_key == "decision" and is_nil(n.retired_at),
        where:
          (f.project_id == ^project_id or
             (is_nil(f.project_id) and n.project_id == ^project_id)) and
            f.status == :current and is_nil(f.retired_at) and
            (is_nil(f.valid_from) or f.valid_from <= ^now) and
            (is_nil(f.valid_to) or f.valid_to > ^now),
        where: ^rule_source(),
        order_by: f.ref,
        select: {f.ref, f.updated_at, f.predicate, f.qualifiers, f.value}
    )
    |> Enum.map(fn
      {ref, at, "note", qualifiers, _} -> {ref, at, qualifiers["applies_to"]}
      {ref, at, "agreement", _, text} -> {ref, at, directive(text)}
    end)
  end

  # Older releases left owner notes unreviewed. Only the original ledger
  # insert proves authorship. A later citation or edit does not.
  defp rule_source do
    dynamic(
      [fact: f],
      (f.predicate == "note" and
         (f.review == :confirmed or
            not starts_with(coalesce(fragment("?->>'applies_to'", f.qualifiers), ""), "protect:") or
            (f.review == :unreviewed and not f.agent_changed and
               exists(
                 from r in "change_rows",
                   join: c in "changes",
                   on: c.id == r.change_id,
                   where: r.table_name == "facts" and r.op == "INSERT",
                   where: r.row_id == type(parent_as(:fact).id, :string),
                   where: c.actor_kind in ^LegacyOwner.spellings("owner"),
                   select: 1
               )))) or
        (f.predicate == "agreement" and f.review == :confirmed and
           fragment("?->>'role' = 'owner'", f.qualifiers))
    )
  end

  # Only a complete owner directive is executable. Never infer policy from prose.
  defp directive("protect:" <> path = rule) when path != "", do: rule

  defp directive(text) when is_binary(text) do
    case Regex.run(~r/\Adeny (profile|account|model) ([a-z]+)\/(\S+)\z/, text) do
      [_, kind, harness, value] -> {:deny, kind, harness, value}
      _ -> nil
    end
  end

  defp directive(_), do: nil

  def quiet?(
        %{predicate: "agreement", qualifiers: %{"role" => "provisional"}, review: :unreviewed} =
          fact
      ),
      do: is_nil(reason(fact))

  def quiet?(_), do: false

  # Who decided, why and what a decision replaced.
  @record ~w(decided_by because supersedes)

  @doc """
  Drops quiet inferences, and with one the record of who decided, why and
  what it replaced, unless the decision has another claim or the record needs
  review. `fact` reads the fact from a row. When `rows` are only some of a
  decision's facts, `standing` holds the rows to judge it by.
  """
  def without_quiet(rows, fact \\ & &1, standing \\ nil) do
    {quiet, claims} = (standing || rows) |> Enum.map(fact) |> Enum.split_with(&quiet?/1)
    alone = MapSet.difference(MapSet.new(quiet, & &1.subject_id), claimed(claims))

    Enum.reject(rows, fn row ->
      f = fact.(row)
      quiet?(f) or (settled_record?(f) and f.subject_id in alone)
    end)
  end

  defp settled_record?(fact), do: fact.predicate in @record and is_nil(reason(fact))

  # The subjects with a claim of their own beside the record.
  defp claimed(facts) do
    for f <- facts, f.predicate not in ["belongs_to" | @record], into: MapSet.new() do
      f.subject_id
    end
  end

  @doc """
  Leaves the settled record of each decision out of a query with a `:fact`
  binding, unless the decision has no other claim among the facts `standing`
  selects. The SQL form of `without_record/1`, for a list read in pages.
  """
  def without_record(query, standing) do
    claimed =
      from [fact: f] in standing,
        where: f.predicate not in ^["belongs_to" | @record],
        select: f.subject_id

    review = from r in subquery(Ontology.needs_review_subquery()), select: r.fact_id

    where(
      query,
      [fact: f],
      f.predicate not in @record or f.status == :conflict or
        (f.agent_changed and f.review == :unreviewed) or f.id in subquery(review) or
        f.subject_id not in subquery(claimed)
    )
  end

  @doc """
  The `{name, ref}` of each decision that replaced one of `ids` and of the
  fact that says so, by the replaced decision's node id.
  """
  def replacing([], _domain), do: %{}

  def replacing(ids, domain) do
    standing =
      from [fact: f, subject: s, object: o] in Ontology.project_history_query(domain),
        where: is_nil(f.retired_at) and f.status != :replaced,
        where: is_nil(s.retired_at) and is_nil(o.retired_at)

    replacing =
      from [fact: f] in standing,
        where: f.predicate == "supersedes" and f.object_node_id in ^ids,
        select: f.subject_id

    from([fact: f] in standing, where: f.subject_id in subquery(replacing), preload: :subject)
    |> Ontology.with_needs_review()
    |> Repo.all()
    |> without_quiet()
    |> then(fn facts -> replacements(for f <- facts, do: {f, {f.subject.name, f.ref}}) end)
  end

  @doc """
  The names of the decisions that replaced each decision, by its node id, from
  `{fact, subject name}` pairs. A replacement with no claim left, such as one
  the owner retired, counts for nothing. Neither does one from a linked machine
  that waits for the owner (`Ontic.Ontology.Sync.Said`).
  """
  def replacements(named) do
    claimed = named |> Enum.map(&elem(&1, 0)) |> claimed()

    links = Enum.filter(named, fn {f, _} -> f.predicate == "supersedes" end)
    there = for({%{written_by: "" <> _} = f, _} <- links, do: f.id) |> Said.there()

    links
    |> Enum.filter(fn {f, _} -> f.subject_id in claimed end)
    |> Enum.reject(fn {f, _} -> match?(%{what: "replaces"}, there[f.id]) end)
    |> Enum.group_by(fn {fact, _} -> fact.object_node_id end, fn {_, name} -> name end)
  end

  @doc "The names of the decisions that replaced one, in words, or nil for none."
  def superseded_words([]), do: nil
  def superseded_words(names), do: names |> Enum.sort() |> Enum.join(", ")

  def reason(%{there: %{what: "ended", machine: machine}}),
    do: "It ended on #{machine}. Keep it or end it here."

  def reason(%{there: %{what: "changed", machine: machine}}),
    do: "Its dates or qualifiers changed on #{machine}. Keep it or take the change."

  def reason(%{there: %{what: "replaces"}}),
    do: "It came from a linked machine and would replace a confirmed decision. Review it first."

  def reason(%{needs_review: true}), do: "A premise changed. Revisit this plan."
  def reason(%{status: :conflict}), do: "Two claims disagree. Review both."

  def reason(%{agent_changed: true, review: :unreviewed}),
    do: "An agent changed a reviewed decision."

  def reason(_), do: nil

  @receipt ~r/^(?:batch +#?[0-9]+ +)?(?:shipped live|deployed to|deploy receipt|live on) .*(?:at [a-f0-9]{7,40}|pid [0-9]+|deploy [a-f0-9-]{7,})(?:[^a-z0-9]|$)/i

  def activity?("pull_request", _), do: true

  def activity?("project", %{predicate: "note", value_text: text}),
    do: Regex.match?(@receipt, text || "")

  def activity?(_, _), do: false

  # Apply before ranking so activity cannot displace a reference or inflate
  # its page count.
  def reference_rows(query, project) do
    ids = Projects.node_ids(project)

    ranked =
      from [subject: s, fact: f] in query,
        where: s.kind_key not in ["decision", "pull_request"] and f.predicate != "belongs_to",
        where: not (s.kind_key == "project" and f.predicate == "status"),
        where: f.id not in ^receipts(project, ids),
        windows: [
          item: [
            partition_by:
              fragment(
                "CASE WHEN ? THEN coalesce(?, ?) ELSE ? END",
                f.subject_id in ^ids,
                f.object_node_id,
                f.subject_id,
                f.subject_id
              ),
            order_by: [desc: f.inserted_at, desc: f.ref]
          ]
        ],
        select: %{id: f.id, place: over(row_number(), :item)}

    latest = from r in subquery(ranked), where: r.place == 1, select: r.id
    where(query, [fact: f], f.id in subquery(latest))
  end

  # The project's live notes that only record a deploy. Matched here because not
  # every database has regular expressions, so SQL only narrows by how @receipt
  # may begin. `s` lets one run over several lines.
  defp receipts(project, ids) do
    receipt = Regex.compile!(Regex.source(@receipt), "is")

    from(f in Fact,
      join: s in assoc(f, :subject),
      where: s.kind_key == "project" and f.predicate == "note",
      where: is_nil(f.retired_at) and f.status != :replaced,
      where: f.project_id == ^project.id or f.subject_id in ^ids or f.object_node_id in ^ids,
      where:
        starts_with(fragment("lower(?)", f.value_text), "batch ") or
          starts_with(fragment("lower(?)", f.value_text), "shipped live ") or
          starts_with(fragment("lower(?)", f.value_text), "deployed to ") or
          starts_with(fragment("lower(?)", f.value_text), "deploy receipt ") or
          starts_with(fragment("lower(?)", f.value_text), "live on "),
      select: {f.id, f.value_text}
    )
    |> Repo.all()
    |> Enum.flat_map(fn {id, text} -> if Regex.match?(receipt, text), do: [id], else: [] end)
  end

  def claims(group) do
    claims =
      Enum.reject(
        group,
        &(&1.predicate == "status" and &1.value_text in ["accepted", "active", "decided"] and
            is_nil(reason(&1)))
      )

    if Enum.all?(claims, &(&1.predicate in @record)), do: group, else: claims
  end

  # The record reads in the decision's panel, so it takes no row beside the
  # decision's own claim.
  defp without_record(claims) do
    rest = Enum.reject(claims, &settled_record?/1)
    if rest == [], do: claims, else: rest
  end

  def project(rows) do
    rows =
      rows
      |> Enum.reject(&activity?(&1.subject.kind_key, &1))
      |> Enum.reject(
        &(&1.predicate == "belongs_to" or &1.status == :replaced or &1.retired_at != nil)
      )
      |> without_quiet()

    replacements = replacements(for f <- rows, do: {f, f.subject.name})

    rows
    |> Enum.map(&%{&1 | superseded_by: Map.get(replacements, &1.subject_id, [])})
    |> Enum.group_by(& &1.subject_id)
    |> Enum.flat_map(fn {_, group} ->
      if hd(group).subject.kind_key == "decision" do
        group |> claims() |> without_record()
      else
        [
          Enum.min_by(
            group,
            &{is_nil(reason(&1)), -DateTime.to_unix(&1.inserted_at, :microsecond), &1.ref}
          )
        ]
      end
    end)
    |> Enum.sort_by(&{-DateTime.to_unix(&1.inserted_at, :microsecond), &1.ref})
    |> Enum.reject(
      &(&1.subject.kind_key == "project" and &1.predicate in ["status", "belongs_to"])
    )
    |> Enum.group_by(fn f ->
      cond do
        reason(f) -> :attention
        f.subject.kind_key == "decision" -> :current
        true -> :reference
      end
    end)
    |> then(&Map.merge(%{current: [], attention: [], reference: []}, &1))
  end

  def read(project) do
    ids = Projects.node_ids(project)

    references =
      from([fact: f, subject: s, object: o] in Ontology.project_history_query(project.domain),
        where: f.project_id == ^project.id or f.subject_id in ^ids or f.object_node_id in ^ids,
        where:
          is_nil(f.retired_at) and f.status != :replaced and is_nil(s.retired_at) and
            is_nil(o.retired_at)
      )
      |> reference_rows(project)
      |> order_by([fact: f], desc: f.inserted_at, desc: f.ref)
      |> preload([fact: f, subject: s, object: o], subject: s, object_node: o)
      |> Repo.all()

    projection = agreements(project)
    affected = MapSet.new(projection.attention, & &1.id)
    %{projection | reference: Enum.reject(references, &MapSet.member?(affected, &1.id))}
  end

  @doc """
  The decisions of a project: `current`, those that need `attention` and the `history`. `only` is
  the one domain of a link, for what such a link may see (`Ontology.of_domain/2`).
  """
  def agreements(project, only \\ nil) do
    ids = Projects.node_ids(project)

    from([fact: f, subject: s, object: o] in Ontology.project_history_query(project.domain),
      where: f.project_id == ^project.id or f.subject_id in ^ids or f.object_node_id in ^ids,
      where:
        s.kind_key == "decision" or
          exists(from d in Derivation.active(), where: d.derived_fact_id == parent_as(:fact).id),
      where: is_nil(s.retired_at) and is_nil(o.retired_at),
      order_by: [desc: f.inserted_at, asc: f.ref],
      preload: [subject: s, object_node: o]
    )
    |> Ontology.of_domain(only)
    |> Repo.all()
    |> attach_agreement_flags(project.domain == :personal)
    |> then(fn facts ->
      {history, standing} =
        Enum.split_with(facts, &(&1.status == :replaced or &1.retired_at != nil))

      Map.put(project(standing), :history, Enum.filter(history, &(&1.predicate != "belongs_to")))
    end)
  end

  defp attach_agreement_flags([], _personal?), do: []

  defp attach_agreement_flags(facts, personal?) do
    ids = Enum.map(facts, & &1.id)
    standing_ids = for f <- facts, is_nil(f.retired_at) and f.status != :replaced, do: f.id

    {gone, review, there} =
      Repo.read_many([
        fn -> Ontology.missing_origins_for(ids, personal?) end,
        fn -> Ontology.needs_review_for(standing_ids) end,
        fn -> Said.there(standing_ids) end
      ])

    Enum.map(facts, fn fact ->
      %{
        fact
        | source_gone: MapSet.member?(gone, fact.id),
          needs_review: MapSet.member?(review, fact.id),
          there: there[fact.id]
      }
    end)
  end

  def dependents(project, id, only \\ nil) do
    ids = Projects.node_ids(project)

    from([fact: f, subject: s, object: o] in Ontology.project_history_query(project.domain),
      where: is_nil(s.retired_at) and is_nil(o.retired_at),
      join: d in ^Derivation.active(),
      on: d.derived_fact_id == f.id,
      where:
        is_nil(f.retired_at) and d.premise_fact_id == ^id and is_nil(d.settled_at) and
          f.status != :replaced,
      where: f.project_id == ^project.id or f.subject_id in ^ids or f.object_node_id in ^ids,
      order_by: [asc: s.name],
      select: {f.ref, s.name},
      limit: 12
    )
    |> Ontology.of_domain(only)
    |> Repo.all()
  end
end
