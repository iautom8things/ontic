defmodule Ontic.Ontology.Resolver do
  @moduledoc """
  Classifies already authorized facts. Legacy notes describe agreements but
  never grant permissions. The ledger keeps every supporting and activity row.
  """
  import Ecto.Query
  alias Ontic.{Ontology, Projects, Repo}
  alias Ontic.Ontology.Derivation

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
            fragment("coalesce(?->>'applies_to', '') NOT LIKE 'protect:%'", f.qualifiers) or
            (f.review == :unreviewed and not f.agent_changed and
               fragment(
                 """
                 EXISTS (SELECT 1 FROM change_rows r JOIN changes c ON c.id = r.change_id
                         WHERE r.table_name = 'facts' AND r.row_id = ?::text
                           AND r.op = 'INSERT' AND c.actor_kind = ANY(?))
                 """,
                 f.id,
                 type(^Ontic.Compat.LegacyOwner.spellings("owner"), {:array, :string})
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

    latest =
      from [fact: f] in query,
        distinct:
          fragment(
            "CASE WHEN ? = ANY(?) THEN coalesce(?, ?) ELSE ? END",
            f.subject_id,
            type(^ids, {:array, Ecto.UUID}),
            f.object_node_id,
            f.subject_id,
            f.subject_id
          ),
        order_by: [desc: f.inserted_at, desc: f.ref],
        select: f.id

    latest =
      where(
        latest,
        [subject: s, fact: f],
        s.kind_key not in ["decision", "pull_request"] and f.predicate != "belongs_to" and
          not (s.kind_key == "project" and
                 (f.predicate == "status" or
                    (f.predicate == "note" and
                       fragment("coalesce(?, '') ~* ?", f.value_text, ^Regex.source(@receipt)))))
      )

    where(query, [fact: f], f.id in subquery(latest))
  end

  def claims(group) do
    claims =
      Enum.reject(
        group,
        &(&1.predicate == "status" and &1.value_text in ["accepted", "active", "decided"] and
            is_nil(reason(&1)))
      )

    if claims == [], do: group, else: claims
  end

  def project(rows) do
    rows
    |> Enum.reject(&quiet?/1)
    |> Enum.reject(&activity?(&1.subject.kind_key, &1))
    |> Enum.reject(
      &(&1.predicate == "belongs_to" or &1.status == :replaced or &1.retired_at != nil)
    )
    |> Enum.group_by(& &1.subject_id)
    |> Enum.flat_map(fn {_, group} ->
      if hd(group).subject.kind_key == "decision" do
        claims(group)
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

  def agreements(project) do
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

    {gone, review} =
      Repo.read_many([
        fn -> Ontology.missing_origins_for(ids, personal?) end,
        fn -> Ontology.needs_review_for(standing_ids) end
      ])

    Enum.map(facts, fn fact ->
      %{
        fact
        | source_gone: MapSet.member?(gone, fact.id),
          needs_review: MapSet.member?(review, fact.id)
      }
    end)
  end

  def dependents(project, id) do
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
    |> Repo.all()
  end
end
