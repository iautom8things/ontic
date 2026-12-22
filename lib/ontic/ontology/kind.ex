defmodule Ontic.Ontology.Kind do
  @moduledoc """
  A node kind. Seeds approve the core kinds; an agent's proposal waits as
  status proposed until the owner approves it, and no node may use it before.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [:key, :label],
    system_only: [:family, :glyph, :status],
    topics: ["ontology"]

  @type t :: %__MODULE__{}

  @families [:people, :decisions, :work, :artifacts, :agents, :sources]

  schema "kinds" do
    field :key, :string
    field :label, :string
    field :family, Ecto.Enum, values: @families
    field :glyph, :string
    field :status, Ecto.Enum, values: [:approved, :proposed]
    timestamps()
  end

  @doc false
  def changeset(kind, attrs) do
    kind
    |> Ecto.Changeset.cast(attrs, [:key, :label, :family, :glyph])
    |> Ecto.Changeset.validate_required([:key, :label, :family])
    |> Ecto.Changeset.validate_format(:key, ~r/\A[a-z][a-z0-9_]*\z/)
    |> Ecto.Changeset.unique_constraint(:key)
  end
end
