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
  alias Ontic.Repo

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
    id = Ecto.UUID.dump!(project_id)

    %{
      exact_duplicates: exact(id),
      unapproved_predicates: unapproved(id),
      near_duplicates: near(id)
    }
  end

  defp exact(id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT array_agg(f.id::text ORDER BY f.inserted_at)
        FROM facts f
        WHERE f.project_id = $1 AND f.retired_at IS NULL AND f.status <> 'replaced'
        GROUP BY f.subject_id, f.predicate,
                 coalesce(f.object_node_id::text,
                          lower(regexp_replace(btrim(f.value_text), '\\s+', ' ', 'g')))
        HAVING count(*) > 1
        """,
        [id]
      )

    Enum.map(rows, &hd/1)
  end

  defp unapproved(id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT f.id::text, f.predicate
        FROM facts f
        WHERE f.project_id = $1 AND f.retired_at IS NULL
          AND NOT EXISTS (SELECT 1 FROM link_kinds k WHERE k.key = f.predicate AND k.status = 'approved')
        """,
        [id]
      )

    Enum.map(rows, fn [fact_id, predicate] -> %{fact_id: fact_id, predicate: predicate} end)
  end

  defp near(id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT a.id::text, b.id::text, similarity(a.value_text, b.value_text)::float
        FROM facts a
        JOIN facts b
          ON b.subject_id = a.subject_id AND b.predicate = a.predicate AND a.id < b.id
        WHERE a.project_id = $1 AND b.project_id = $1
          AND a.retired_at IS NULL AND b.retired_at IS NULL
          AND a.status <> 'replaced' AND b.status <> 'replaced'
          AND a.value_text IS NOT NULL AND b.value_text IS NOT NULL
          AND similarity(a.value_text, b.value_text) >= $2
        ORDER BY 3 DESC
        """,
        [id, @threshold]
      )

    Enum.map(rows, fn [a, b, similarity] ->
      %{a: a, b: b, similarity: Float.round(similarity, 2)}
    end)
  end
end
