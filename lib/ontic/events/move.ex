defmodule Ontic.Events.Move do
  @moduledoc """
  Another machine began to read a login that is kept here (ontic.events.lead): `from`, `to` and
  why. Without a name no machine could read, until the next one. `away` did not answer, `signed_out` needs a sign-in, `back` was steady again, and `owner`
  chose it.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "event_moves" do
    belongs_to :source, Ontic.Events.Source
    field :from, :string
    field :to, :string
    field :reason, Ecto.Enum, values: [:away, :signed_out, :back, :owner]
    timestamps(updated_at: false)
  end
end
