defmodule Ontic.Backfill.Audit do
  @moduledoc """
  The duplicate audit (ontic.backfill.duplicate_audit) over a project's
  standing facts, the measure behind "each fact once with all its sources":

    * exact duplicates: standing facts that share subject, predicate and
      normalized object. The facts_one_standing index keeps this at zero;
      the audit checks it.
    * unapproved predicates: facts whose predicate names no approved link
      kind. `Ontic.Ontology.assert/3` keeps this at zero; the audit checks
      it.
    * near duplicates: pairs of standing facts with one subject and
      predicate whose value_text trigram similarity is at least 0.8, each a
      proposed merge in the digest.
  """
  import Ecto.Query, only: [from: 2, subquery: 1]
  import Ontic.Repo.Dialect, only: [squeezed: 1]

  alias Ontic.Ontology.{Fact, LinkKind}
  alias Ontic.Repo

  @db Application.compile_env(:ontic, :db, :postgres)

  @threshold 0.8

  @doc "The near-duplicate threshold: #{@threshold}."
  def threshold, do: @threshold

  @doc """
  The audit for `project_id`: `%{exact_duplicates: [...],
  unapproved_predicates: [...], near_duplicates: [...]}`. Each exact
  duplicate lists the fact ids that share a key, each unapproved predicate
  its fact id and predicate, and each near duplicate its two fact ids and
  their similarity, most similar first.
  """
  @spec run(String.t()) :: map()
  def run(project_id) do
    %{
      exact_duplicates: exact(project_id),
      unapproved_predicates: unapproved(project_id),
      near_duplicates: near(project_id)
    }
  end

  # The keys are compared in the database, so only duplicates are loaded.
  defp exact(project_id) do
    keyed =
      from f in standing(project_id),
        select: %{
          id: f.id,
          inserted_at: f.inserted_at,
          subject_id: f.subject_id,
          predicate: f.predicate,
          key: coalesce(type(f.object_node_id, :string), squeezed(f.value_text))
        }

    counted =
      from f in subquery(keyed),
        windows: [same: [partition_by: [f.subject_id, f.predicate, f.key]]],
        select: %{
          id: f.id,
          inserted_at: f.inserted_at,
          subject_id: f.subject_id,
          predicate: f.predicate,
          key: f.key,
          count: over(count(f.id), :same)
        }

    Repo.all(
      from f in subquery(counted),
        where: f.count > 1,
        order_by: [asc: f.inserted_at],
        select: {{f.subject_id, f.predicate, f.key}, f.id}
    )
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.values()
  end

  defp standing(project_id) do
    from f in Fact,
      where: f.project_id == ^project_id and is_nil(f.retired_at) and f.status != :replaced
  end

  defp unapproved(project_id) do
    approved =
      from k in LinkKind, where: k.key == parent_as(:fact).predicate and k.status == :approved

    Repo.all(
      from f in Fact,
        as: :fact,
        where: f.project_id == ^project_id and is_nil(f.retired_at) and not exists(approved),
        select: %{fact_id: f.id, predicate: f.predicate}
    )
  end

  if @db == :sqlite do
    alias Ontic.Search.Trigram

    defp near(project_id) do
      Repo.all(
        from f in standing(project_id),
          where: not is_nil(f.value_text),
          select: {{f.subject_id, f.predicate}, {f.id, f.value_text}}
      )
      |> Enum.group_by(&elem(&1, 0), fn {_slot, {id, text}} ->
        {id, Trigram.set(text)}
      end)
      |> Enum.flat_map(fn {_slot, facts} ->
        facts |> Enum.sort_by(&elem(&1, 0)) |> near_pairs()
      end)
      |> Enum.sort_by(& &1.similarity, :desc)
      |> Enum.map(&%{&1 | similarity: Float.round(&1.similarity, 2)})
    end

    defp near_pairs([]), do: []

    defp near_pairs([{a, grams} | rest]) do
      for {b, others} <- rest,
          similarity = Trigram.similarity(grams, others),
          similarity >= @threshold,
          reduce: near_pairs(rest) do
        pairs -> [%{a: a, b: b, similarity: similarity} | pairs]
      end
    end
  else
    defp near(project_id) do
      pairs =
        from a in standing(project_id),
          join: b in subquery(standing(project_id)),
          on: b.subject_id == a.subject_id and b.predicate == a.predicate and a.id < b.id,
          where: not is_nil(a.value_text) and not is_nil(b.value_text),
          select: %{
            a: a.id,
            b: b.id,
            similarity: type(fragment("similarity(?, ?)", a.value_text, b.value_text), :float)
          }

      Repo.all(
        from p in subquery(pairs),
          where: p.similarity >= ^@threshold,
          order_by: [desc: p.similarity]
      )
      |> Enum.map(&%{&1 | similarity: Float.round(&1.similarity, 2)})
    end
  end
end
