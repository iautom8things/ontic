defmodule Ontic.Ontology.Fact do
  @moduledoc """
  A statement in the Wikidata sense: a subject node, a predicate naming an
  approved link kind, and an object node or a value, with world time
  (`valid_from`, `valid_to`), system time (`inserted_at`, `retired_at`),
  a status and a review state.

  `object_key` is the object in one comparable string (`node:<id>` or
  `value:<hash>`), so one standing row per subject, predicate and object
  is a unique index. `ref` is the citation code, `f-` plus 6 characters
  and a check character (`Ontic.Ontology.Ref`).

  `end_reason` says why a fact stopped standing: a later value superseded
  it, it lost a conflict, the owner overrode, combined or retracted it, a
  merge folded it into another fact, or the owner put it away with many others
  (`Ontic.Ontology.PutAway`), which says nothing against its value. `corrected_from_id` names the fact
  the owner's correction replaced; `replaced_by_id` stays the timeline's link.

  `qualifiers` says how the statement holds (`Ontic.Ontology.Qualifiers`):
  flat strings from a closed list of keys, kept out of `object_key`.

  `life_rev` and `review_rev` count the changes to its life and to its review, for
  linked machines (`Ontic.Ontology.Sync`). A trigger raises them, never a writer.
  `written_by` says who wrote a fact that came from a linked machine.

  `derived_from` and `needs_review` are read-time: the premise refs a fact
  was derived from (`Ontic.Ontology.Derivation`), and whether one of them
  stopped standing since the owner last confirmed it, or something from a linked
  machine waits on it, which `there` says (`Ontic.Ontology.Sync.Said`). Reads that load them say
  so; elsewhere they stay empty and false. `superseded_by` is read-time too:
  `Ontic.Ontology.Resolver` names the decisions that replaced this one.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [:value, :value_text, :qualifiers],
    system_only: [:ref, :predicate, :object_key, :status, :review, :end_reason, :written_by],
    topics: [:project, "facts:global"]

  alias Ontic.Ontology.{FactSource, Node}

  @type t :: %__MODULE__{}

  @end_reasons [
    :superseded,
    :conflict_lost,
    :overridden,
    :combined,
    :retracted,
    :merged,
    :put_away
  ]

  schema "facts" do
    field :ref, :string
    belongs_to :subject, Node
    field :predicate, :string
    belongs_to :object_node, Node
    field :value, Ontic.Ontology.JSON
    field :value_text, :string
    field :qualifiers, :map, default: %{}
    field :object_key, :string
    field :project_id, Ecto.UUID
    field :valid_from, :utc_datetime_usec
    field :valid_to, :utc_datetime_usec
    field :retired_at, :utc_datetime_usec
    field :status, Ecto.Enum, values: [:current, :replaced, :conflict]
    field :review, Ecto.Enum, values: [:unreviewed, :confirmed, :corrected, :overridden]
    belongs_to :replaced_by, __MODULE__
    field :end_reason, Ecto.Enum, values: @end_reasons
    field :corrected_from_id, Ecto.UUID
    field :agent_changed, :boolean, default: false
    field :life_rev, :integer, default: 1
    field :review_rev, :integer, default: 1
    field :written_by, :string
    field :source_gone, :boolean, virtual: true, default: false
    field :derived_from, {:array, :string}, virtual: true, default: []
    field :needs_review, :boolean, virtual: true, default: false
    field :there, :map, virtual: true
    field :superseded_by, {:array, :string}, virtual: true, default: []
    has_many :fact_sources, FactSource
    timestamps()
  end

  @doc "Whether a fact stands: neither retired nor replaced."
  @spec standing?(t()) :: boolean()
  def standing?(%__MODULE__{retired_at: nil, status: status}), do: status != :replaced
  def standing?(%__MODULE__{}), do: false

  @doc "Why a fact can stop standing."
  @spec end_reasons() :: [atom()]
  def end_reasons, do: @end_reasons

  @doc """
  Whether a replaced fact sits on its slot's world-time timeline: a later
  value superseded it. A fact that lost a conflict, was overridden,
  combined, retracted or merged did not end at a time, so it sits off the
  timeline. A replaced fact with no end_reason and no valid_to is a
  conflict loser written before end_reason existed (read until ONT2).
  """
  @spec on_timeline?(t()) :: boolean()
  def on_timeline?(%__MODULE__{retired_at: %DateTime{}}), do: false
  def on_timeline?(%__MODULE__{status: :replaced, end_reason: :superseded}), do: true
  def on_timeline?(%__MODULE__{status: :replaced, end_reason: nil, valid_to: to}), do: to != nil
  def on_timeline?(%__MODULE__{status: :replaced}), do: false
  def on_timeline?(%__MODULE__{}), do: true
end
