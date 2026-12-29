defmodule Ontic.Events.Match do
  @moduledoc "An event that a subscription wanted, once for both (ontic.events.once)."
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "event_matches" do
    belongs_to :subscription, Ontic.Events.Subscription
    belongs_to :record, Ontic.Events.Record
    belongs_to :delivery, Ontic.Events.Delivery
    timestamps(updated_at: false)
  end
end
