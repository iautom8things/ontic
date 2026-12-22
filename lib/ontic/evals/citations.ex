defmodule Ontic.Evals.Citations do
  @moduledoc """
  Sorts the refs an answer's `[[f-...]]` markers name
  (ontic.evals.citations_served_only), from C3's turn check (the turn's
  `cited_refs`) and B2's served refs (`Ontic.Tools.served_refs/2`):

    * cited: refs served to that session in that turn, with the source ids
      of their facts, in order of first citation;
    * unserved: refs of existing facts the session was not served in that
      turn;
    * unknown: refs that match no fact.

  Only cited refs count as citations.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Repo, Tools}
  alias Ontic.Ontology.{Fact, FactSource}

  @type t :: %{
          cited_refs: [String.t()],
          cited_source_ids: [String.t()],
          unserved_refs: [String.t()],
          unknown_refs: [String.t()]
        }

  @doc "Sorts `refs`, the refs an answer cites, for turn `turn` of session `session_id`."
  @spec sort(String.t(), pos_integer(), [String.t()]) :: t()
  def sort(session_id, turn, refs) do
    refs = Enum.uniq(refs)
    served = MapSet.new(Tools.served_refs(session_id, turn))
    facts = Map.new(Repo.all(from f in Fact, where: f.ref in ^refs, select: {f.ref, f.id}))

    {known, unknown} = Enum.split_with(refs, &Map.has_key?(facts, &1))
    {cited, unserved} = Enum.split_with(known, &MapSet.member?(served, &1))

    %{
      cited_refs: cited,
      cited_source_ids: source_ids(Enum.map(cited, &facts[&1])),
      unserved_refs: unserved,
      unknown_refs: unknown
    }
  end

  # The facts' source ids, each once, in the order the facts were cited.
  defp source_ids([]), do: []

  defp source_ids(fact_ids) do
    by_fact =
      Repo.all(
        from fs in FactSource,
          where: fs.fact_id in ^fact_ids,
          order_by: [asc: fs.inserted_at, asc: fs.source_id],
          select: {fs.fact_id, fs.source_id}
      )
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))

    fact_ids |> Enum.flat_map(&Map.get(by_fact, &1, [])) |> Enum.uniq()
  end
end
