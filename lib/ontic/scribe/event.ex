defmodule Ontic.Scribe.Event do
  @moduledoc "One observed source revision. The body stays at the origin."
  use Ontic, :schema
  use Ontic.Ledger.Schema, system_only: [:kind, :locator, :digest], topics: [:project]

  schema "scribe_events" do
    field :project_id, Ecto.UUID
    field :kind, Ecto.Enum, values: Ontic.Ontology.Source.scribe_kinds()
    field :locator, :map
    field :digest, :string
    timestamps(updated_at: false)
  end

  def anchor(event, line) do
    Map.merge(event.locator, %{
      "project" => event.project_id,
      "line" => line,
      "sha256" => event.digest
    })
  end
end
