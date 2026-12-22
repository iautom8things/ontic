defmodule Ontic.Ontology.LinkKind do
  @moduledoc """
  A predicate. A fact's predicate always names an approved link kind.
  `object` says whether its facts point at a node or hold a value, and
  `cardinality` one makes a different value for the same subject a conflict.
  `from_kinds` and `to_kinds` name the kinds it links.

  `value_type` types a value predicate's values: text (anything, the
  default), date, datetime, number, boolean, or enum, one of
  `allowed_values`. `acyclic` refuses a link that closes a loop, and
  `irreflexive` one from a node to itself. Only Ontic sets these four, never
  a proposal.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [:key, :label, :from_kinds, :to_kinds],
    system_only: [
      :object,
      :cardinality,
      :status,
      :value_type,
      :allowed_values,
      :acyclic,
      :irreflexive
    ],
    topics: ["ontology"]

  @type t :: %__MODULE__{}

  @value_types [:text, :date, :datetime, :number, :boolean, :enum]

  schema "link_kinds" do
    field :key, :string
    field :label, :string
    field :from_kinds, {:array, :string}, default: []
    field :to_kinds, {:array, :string}, default: []
    field :object, Ecto.Enum, values: [:node, :value], default: :node
    field :cardinality, Ecto.Enum, values: [:one, :many]
    field :status, Ecto.Enum, values: [:approved, :proposed]
    field :value_type, Ecto.Enum, values: @value_types, default: :text
    field :allowed_values, {:array, :string}, default: []
    field :acyclic, :boolean, default: false
    field :irreflexive, :boolean, default: false
    timestamps()
  end

  @doc false
  def changeset(link_kind, attrs) do
    link_kind
    |> Ecto.Changeset.cast(attrs, [:key, :label, :from_kinds, :to_kinds, :object, :cardinality])
    |> Ecto.Changeset.validate_required([:key, :label, :cardinality])
    |> Ecto.Changeset.validate_format(:key, ~r/\A[a-z][a-z0-9_]*\z/)
    |> Ecto.Changeset.unique_constraint(:key)
  end
end
