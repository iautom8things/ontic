defmodule Ontic.Scribe.Proposal do
  @moduledoc "A screened line awaiting review. Its pending item owns the review state."
  use Ontic, :schema
  use Ontic.Ledger.Schema, agent_writable: [:excerpt], topics: [:project]

  schema "scribe_proposals" do
    belongs_to :event, Ontic.Scribe.Event
    field :project_id, Ecto.UUID
    field :item_id, Ecto.UUID
    field :line, :integer
    field :excerpt, :string
    timestamps(updated_at: false)
  end

  def value(:truth_snapshot, text), do: Jason.decode!(text)["value"]
  def value(_, text), do: text
end
