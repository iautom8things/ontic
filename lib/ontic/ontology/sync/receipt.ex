defmodule Ontic.Ontology.Sync.Receipt do
  @moduledoc """
  What one write of an import took in (`Ontic.Ontology.Sync`): the machine it came from and
  the facts that were new here. History has no row for each of those, only for the facts it
  changed, under the same change.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    system_only: [:machine, :fact_ids],
    topics: [:project, "facts:global", "fact_sources:global", "nodes:global"]

  @type t :: %__MODULE__{}

  schema "fact_sync_receipts" do
    field :project_id, Ecto.UUID
    field :machine, :string
    field :change_id, Ecto.UUID
    field :fact_ids, {:array, Ecto.UUID}
    field :changed, :integer
    timestamps(updated_at: false)
  end
end
