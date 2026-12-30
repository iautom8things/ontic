defmodule Ontic.Ontology.Sync.Landed do
  @moduledoc """
  A fact that came from a linked machine about a thing that is part of another one here. It
  stands about that other one. This keeps the name it was written with, so that it finds its way
  back when the two are taken apart, and travels on with it (`Ontic.Ontology.Sync.Things`). `side` is `subject` or `object`.
  """
  use Ontic, :schema

  @primary_key false
  schema "fact_sync_landed" do
    field :fact_id, Ecto.UUID, primary_key: true
    field :side, :string, primary_key: true
    field :kind_key, :string
    field :name_key, :string
    field :name, :string
  end
end
