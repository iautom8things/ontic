defmodule Ontic.Ontology.Sync.Held do
  @moduledoc """
  A fact the secret scan stopped, with the mark it had then. It stays home and is not
  scanned again while it has that mark (`Ontic.Ontology.Sync.export/2`).
  """
  use Ecto.Schema

  @primary_key {:fact_id, Ecto.UUID, autogenerate: false}
  schema "fact_sync_held" do
    field :mark, :string
  end
end
