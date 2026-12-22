defmodule Ontic.Ontology.Conflict do
  @moduledoc """
  Two facts that disagree on a single-valued predicate. It stays open, with
  its pending item, until the owner resolves it: kept one, kept both, or
  combined the two into one value.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema, system_only: [:status, :resolution], topics: [:project]

  @type t :: %__MODULE__{}

  schema "conflicts" do
    belongs_to :fact_a, Ontic.Ontology.Fact
    belongs_to :fact_b, Ontic.Ontology.Fact
    field :project_id, Ecto.UUID
    field :status, Ecto.Enum, values: [:open, :resolved]
    field :resolution, Ecto.Enum, values: [:kept_a, :kept_b, :kept_both, :combined]
    timestamps()
  end

  @doc "The two facts the conflict names."
  @spec fact_ids(t()) :: [String.t()]
  def fact_ids(%__MODULE__{fact_a_id: a, fact_b_id: b}), do: [a, b]
end
