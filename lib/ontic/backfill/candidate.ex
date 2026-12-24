defmodule Ontic.Backfill.Candidate do
  @moduledoc """
  A fact an extractor proposes (ontic.backfill.extractors_write_candidates):
  subject text and kind, predicate, value (or, for a link kind that points at
  a node, the object's name and kind), the source it came from, when the
  source said it, and the chunk and attempt that produced it. Extractors
  write candidates and never facts; the merge commits them
  (`Ontic.Backfill.Merge`) and records the fact each one landed in.

  `equivalents` lists the other wordings the extractor declared mean the
  same value. `archive` marks a candidate drawn from the triage-chief
  archive, whose text the screen refuses on a finding (the old-secrets
  floor); `redacted` marks one from another source whose text the screen
  stored with [redacted]. `sent_by_agent` says the source message carried a
  marker that an agent sent it for a person. The merge notes that on the
  fact and treats the candidate like any other.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    agent_writable: [
      :subject,
      :subject_kind,
      :predicate,
      :value,
      :object_kind,
      :equivalents,
      :excerpt
    ],
    system_only: [:source_kind, :locator, :status, :note],
    topics: [:project]

  @type t :: %__MODULE__{}

  schema "fact_candidates" do
    field :run_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :chunk_id, Ecto.UUID
    field :attempt, :integer
    field :source_kind, Ecto.Enum, values: Ontic.Ontology.Source.kinds()
    field :locator, :map
    field :observed_at, :utc_datetime_usec
    field :author_account_id, Ecto.UUID
    field :subject, :string
    field :subject_kind, :string
    field :predicate, :string
    field :value, :string
    field :object_kind, :string
    field :valid_from, :utc_datetime_usec
    field :equivalents, {:array, :string}, default: []
    field :excerpt, :string
    field :archive, :boolean, default: false
    field :redacted, :boolean, default: false
    field :sent_by_agent, :boolean, default: false
    field :status, Ecto.Enum, values: [:pending, :merged, :skipped], default: :pending
    field :fact_id, Ecto.UUID
    field :note, :string
    timestamps()
  end

  @doc "The candidate's world time: its own valid_from, else its source's observed_at."
  @spec world_time(t()) :: DateTime.t() | nil
  def world_time(%__MODULE__{valid_from: nil, observed_at: at}), do: at
  def world_time(%__MODULE__{valid_from: at}), do: at
end
