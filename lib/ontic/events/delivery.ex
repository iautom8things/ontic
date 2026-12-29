defmodule Ontic.Events.Delivery do
  @moduledoc """
  One message about events to the place that subscribes (ontic.events.group). While it is
  `waiting`, more events join it. `sending` closes it, so what it says is what its matches are.
  Then it is `woken`, `failed` or `dropped`, with the reason. `turn_id` is the turn that read it.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "event_deliveries" do
    belongs_to :subscription, Ontic.Events.Subscription
    field :kind, Ecto.Enum, values: [:wake, :digest]

    field :status, Ecto.Enum,
      values: [:waiting, :sending, :woken, :failed, :dropped],
      default: :waiting

    field :due_at, :utc_datetime_usec
    field :reason, :string
    field :turn_id, Ecto.UUID
    timestamps()
  end

  @doc "The id of its message, the same at each try."
  @spec message_id(String.t()) :: String.t()
  def message_id(id), do: "event-" <> id
end
