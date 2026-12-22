defmodule Ontic.Ontology.Derivation do
  @moduledoc """
  One derived fact resting on one premise fact (JTMS-lite). A standing
  derived fact needs review while one of its unsettled premises no longer
  stands, read at query time (`Ontic.Ontology.review_state/1`). The owner's
  Confirm settles those rows by setting `settled_at`. Unmerge retires the
  links the merge added.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema, topics: ["fact_derivations:global"]

  import Ecto.Query, only: [from: 2]

  alias Ontic.Ontology.Fact

  @type t :: %__MODULE__{}

  schema "fact_derivations" do
    belongs_to :derived_fact, Ontic.Ontology.Fact
    belongs_to :premise_fact, Ontic.Ontology.Fact
    field :settled_at, :utc_datetime_usec
    field :retired_at, :utc_datetime_usec
    timestamps()
  end

  @spec active() :: Ecto.Query.t()
  def active, do: from(d in __MODULE__, where: is_nil(d.retired_at))

  @doc """
  The derivations of `fact_ids` that Confirm settles: not settled yet, and
  naming a premise that no longer stands (replaced or retired).
  """
  @spec unsettled_changed([String.t()]) :: Ecto.Query.t()
  def unsettled_changed(fact_ids) do
    from d in active(),
      join: p in Fact,
      on: p.id == d.premise_fact_id,
      where: d.derived_fact_id in ^fact_ids and is_nil(d.settled_at),
      where: p.status == :replaced or not is_nil(p.retired_at)
  end
end
