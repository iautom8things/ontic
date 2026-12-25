defmodule Ontic.Evals.Grader do
  @moduledoc """
  The code grader (ontic.evals.grader_rule). It reads an answer's citation
  lists and the question's accepted sources: no model call and no clock,
  so equal inputs give equal results.

    * A question with no accepted source fails with the reason
      `no_accepted_sources`.
    * An answer that cites a ref no fact holds (`unknown_refs`) fails with
      the reason `unknown_refs` and names them: a made-up citation is
      wrong, whatever else the answer cites.
    * Otherwise an answer passes only when the source ids of its cited refs
      include every accepted source and its unserved list is empty.
    * Every result carries `precision`, the share of the cited source ids
      that are accepted ones, from 0.0 to 1.0, worked out on read and never
      stored.
    * A cited fact the owner corrected cites their correction, not the sources
      of the value they corrected away. When the lists carry `cited_refs`,
      the grader follows each cited fact's `corrected_from_id` back through
      every correction and counts those facts' sources too, so a question
      whose accepted source named the old value still passes on the
      corrected one. That is the only database read.

  A failing result names each missing source, each unserved ref and each
  unknown ref. It
  grades Codex, Antigravity and Grok answers at turn end; Claude answers
  wait for the owner (ontic.evals.claude_graded_by_owner).
  """
  import Ecto.Query, only: [from: 2, recursive_ctes: 2, union: 2, with_cte: 3]

  alias Ontic.Ontology.{Fact, FactSource}
  alias Ontic.Repo

  @type result :: %{
          grade: :pass | :fail,
          reason: :no_accepted_sources | :unknown_refs | nil,
          missing: [String.t()],
          unserved: [String.t()],
          unknown: [String.t()],
          precision: float()
        }

  # Corrections of corrections, at most this deep.
  @max_lineage 20

  @doc """
  Grades an answer's `cited_source_ids`, `unserved_refs` and
  `unknown_refs` (default none) against `accepted`.
  """
  @spec grade([String.t()], %{
          :cited_source_ids => [String.t()],
          :unserved_refs => [String.t()],
          optional(:cited_refs) => [String.t()],
          optional(:unknown_refs) => [String.t()],
          optional(atom()) => term()
        }) :: result()
  def grade(accepted, %{cited_source_ids: cited, unserved_refs: unserved} = lists) do
    accepted = Enum.uniq(accepted || [])
    unserved = Enum.uniq(unserved || [])
    unknown = lists |> Map.get(:unknown_refs, []) |> List.wrap() |> Enum.uniq()

    cited =
      Enum.uniq((cited || []) ++ lineage_source_ids(Map.get(lists, :cited_refs) || []))

    missing = Enum.reject(accepted, &(&1 in cited))

    {grade, reason} =
      cond do
        accepted == [] -> {:fail, :no_accepted_sources}
        unknown != [] -> {:fail, :unknown_refs}
        missing == [] and unserved == [] -> {:pass, nil}
        true -> {:fail, nil}
      end

    %{
      grade: grade,
      reason: reason,
      missing: if(accepted == [], do: [], else: missing),
      unserved: unserved,
      unknown: unknown,
      precision: precision(accepted, cited)
    }
  end

  # The share of the cited source ids that are accepted ones.
  defp precision(accepted, cited) do
    matched = Enum.count(cited, &(&1 in accepted))
    matched / max(length(cited), 1)
  end

  @doc """
  The source ids of every fact the facts of `refs` were corrected from,
  through each correction back to the first value.
  """
  @spec lineage_source_ids([String.t()]) :: [String.t()]
  def lineage_source_ids([]), do: []

  def lineage_source_ids(refs) do
    first =
      from f in Fact,
        where: f.ref in ^refs and not is_nil(f.corrected_from_id),
        select: %{id: f.corrected_from_id, depth: 1}

    earlier =
      from f in Fact,
        join: l in "lineage",
        on: f.id == l.id,
        where: not is_nil(f.corrected_from_id) and l.depth < ^@max_lineage,
        select: %{id: f.corrected_from_id, depth: l.depth + 1}

    from(fs in FactSource,
      join: l in "lineage",
      on: fs.fact_id == l.id,
      distinct: true,
      select: fs.source_id
    )
    |> recursive_ctes(true)
    |> with_cte("lineage", as: ^union(first, ^earlier))
    |> Repo.all()
  end
end
