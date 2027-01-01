defmodule Ontic.Fleet.Copies.FactRecord do
  @moduledoc """
  The record of a fact that belongs to no project: what it is about, what it says, and where it
  comes from. Facts of a project go between linked machines by themselves
  (`Ontic.Fleet.FactSync`). One that no longer stands goes too, as they do.

  It is personal when what it is about or points to is. Who made an artifact and where is left
  out, since the artifact's own record has it (`Ontic.Fleet.Copies.ArtifactRecord`).
  """
  @behaviour Ontic.Fleet.Copies.Kind

  import Ecto.Query

  alias Ontic.Fleet.Copies.Row
  alias Ontic.Ontology.{Fact, FactSource, Node}
  alias Ontic.Repo

  @fields ~w(id ref predicate value value_text qualifiers valid_from valid_to retired_at status
             review end_reason replaced_by_id corrected_from_id written_by inserted_at updated_at)a

  @impl true
  def name, do: "fact"

  @impl true
  def rows(domain) do
    unsaid? = Row.unsaid_personal?()

    personal =
      dynamic(
        [f, n, o],
        n.domain == :personal or o.domain == :personal or
          (is_nil(n.domain) and is_nil(o.domain) and ^unsaid?)
      )

    sources = from s in FactSource, group_by: s.fact_id, select: %{id: s.fact_id, n: count(s.id)}

    from([f, n, o] in alone(),
      left_join: s in subquery(sources),
      on: s.id == f.id
    )
    |> Row.rows(personal, domain, more: dynamic([f, n, o, s], coalesce(s.n, 0)))
  end

  @impl true
  def bodies(keys) do
    facts =
      Repo.all(
        from f in Fact,
          where: f.id in ^keys,
          preload: [:subject, :object_node, fact_sources: :source]
      )

    Map.new(facts, fn fact ->
      {fact.id,
       fact
       |> Map.take(@fields)
       |> Map.merge(%{
         subject: about(fact.subject),
         object: about(fact.object_node),
         sources: Enum.map(fact.fact_sources, &source/1)
       })}
    end)
  end

  @doc "How many of them stand."
  @spec standing() :: non_neg_integer()
  def standing do
    Repo.aggregate(
      from(f in alone(), where: is_nil(f.retired_at) and f.status != :replaced),
      :count
    )
  end

  defp alone do
    from f in Fact,
      join: n in Node,
      on: n.id == f.subject_id,
      left_join: o in Node,
      on: o.id == f.object_node_id,
      where: is_nil(f.project_id),
      where: not (n.kind_key == "artifact" and f.predicate in ["made_by", "made_in"])
  end

  defp about(nil), do: nil
  defp about(node), do: Map.take(node, [:id, :kind_key, :name, :aliases, :domain])

  defp source(one) do
    one.source
    |> Map.take([:kind, :locator, :url, :title])
    |> Map.put(:excerpt, one.excerpt)
  end
end
