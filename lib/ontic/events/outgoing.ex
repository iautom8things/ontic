defmodule Ontic.Events.Outgoing do
  @moduledoc """
  An event that waits here until a machine that wished for it says that it has it
  (ontic.events.linked). `event` is what goes over the link, with the wishes it is for.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "peer_event_outbox" do
    belongs_to :source, Ontic.Events.Source
    field :machine, :string
    field :event, :map
    timestamps(updated_at: false)
  end
end
