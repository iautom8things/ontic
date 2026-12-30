defmodule Ontic.Ontology.Sync.Vocabulary do
  @moduledoc """
  The kinds and link kinds that travel with the facts that need them
  (`Ontic.Ontology.Sync`). A row brings only approved ones, and only those that not every
  machine has from the start (`Ontic.Ontology.Seeds`).

  An import adds one whose key nobody has here, as approved, since the owner approved it on
  their other machine. One that is here stays as it is, also when it is only proposed: then
  the fact is refused until the owner approves the kind here too.
  """
  import Ecto.Query

  alias Ontic.{Ledger, Repo}
  alias Ontic.Ontology.{Kind, LinkKind, Seeds}

  @actor {:system, :fact_sync}
  @kind ~w(key label family glyph)a
  @link_kind ~w(key label from_kinds to_kinds object cardinality value_type allowed_values acyclic irreflexive)a

  @doc "The definitions to send, by `{:node | :link, key}`, for these node kinds and predicates."
  @spec definitions([String.t()], [String.t()]) :: %{{:node | :link, String.t()} => map()}
  def definitions(kinds, predicates) do
    kinds = Enum.uniq(kinds) -- Seeds.kind_keys()
    predicates = Enum.uniq(predicates) -- Seeds.link_kind_keys()

    nodes =
      for kind <- approved(Kind, kinds),
          do: {{:node, kind.key}, kind |> Map.take(@kind) |> Map.put(:of, :node)}

    links =
      for kind <- approved(LinkKind, predicates),
          do: {{:link, kind.key}, kind |> Map.take(@link_kind) |> Map.put(:of, :link)}

    Map.new(nodes ++ links)
  end

  defp approved(_schema, []), do: []

  defp approved(schema, keys),
    do: Repo.all(from k in schema, where: k.key in ^keys and k.status == :approved)

  @doc "Adds the definitions that `rows`, as they came, bring and nobody has here."
  @spec add_missing([map()], String.t()) :: :ok
  def add_missing(rows, machine) do
    came =
      for %{"kinds" => kinds} when is_list(kinds) <- rows, kind <- kinds, uniq: true, do: kind

    new =
      for(
        {schema, changeset} <- Enum.map(came, &changeset/1),
        changeset.valid?,
        do: {schema, changeset}
      )
      |> Enum.uniq_by(fn {schema, changeset} -> {schema, key(changeset)} end)
      |> Enum.reject(fn {schema, changeset} ->
        Repo.exists?(from k in schema, where: k.key == ^key(changeset))
      end)

    if new != [] do
      labels =
        Enum.map_join(new, ", ", fn {_schema, c} -> Ecto.Changeset.get_field(c, :label) end)

      {:ok, _} =
        Ledger.transact(@actor, "Took over the kinds #{labels} from #{machine}", fn _change ->
          {:ok,
           for {_schema, changeset} <- new do
             # Somebody may add the same one meanwhile. Theirs stays.
             Repo.insert!(changeset, on_conflict: :nothing, conflict_target: [:key])
           end}
        end)
    end

    :ok
  end

  defp key(changeset), do: Ecto.Changeset.get_field(changeset, :key)

  defp changeset(%{"of" => "node"} = kind),
    do: {Kind, %Kind{} |> Kind.changeset(kind) |> Ecto.Changeset.change(status: :approved)}

  # Only Ontic sets the last four, never a proposal, so its changeset leaves them out.
  defp changeset(%{"of" => "link"} = kind) do
    {LinkKind,
     %LinkKind{}
     |> LinkKind.changeset(kind)
     |> Ecto.Changeset.cast(kind, [:value_type, :allowed_values, :acyclic, :irreflexive])
     |> Ecto.Changeset.change(status: :approved)}
  end

  defp changeset(_other), do: {Kind, Kind.changeset(%Kind{}, %{})}
end
