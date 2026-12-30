defmodule Ontic.Holds.DraftRevision do
  @moduledoc """
  One version of a draft's text (`Ontic.Holds.Draft.revise/5`). `fields` holds the text of every
  field the owner can change, with nil for one the draft lacks, and `screen` what the secret
  screen found in that version. The first change also keeps the agent's text, as version 0.
  A version never changes: Undo adds a new one with an older text.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema, system_only: [:by, :actor, :fields, :screen], topics: ["attention"]

  @type t :: %__MODULE__{}

  schema "draft_revisions" do
    field :hold_id, Ecto.UUID
    field :n, :integer
    field :by, Ecto.Enum, values: [:agent, :owner, :card]
    field :actor, :string
    field :fields, :map
    field :screen, :map, default: %{}
    timestamps()
  end
end
