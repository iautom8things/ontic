defmodule Ontic.Events.Wish do
  @moduledoc """
  What a place on another machine wants to hear of a source here (ontic.events.linked). This
  machine knows the `machine` and an id that says nothing, never the place. `filter` holds kinds
  and resources alone. `text` says that the place looks for words or tells its agents what
  outside authors wrote, so such a text goes along. It is `starting` until a whole read has passed, as a subscription is.

  A wish for states (ontic.events.states) has `wish_gen`, which rises each time the watch begins
  anew, and `home_gen`, the number of its machine's ownership. It is `starting` until its first
  state is in the outbox.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "event_wishes" do
    belongs_to :source, Ontic.Events.Source
    field :machine, :string
    field :wish, :string
    field :filter, :map
    field :text, :boolean, default: false
    field :echoes, :integer, default: 0
    field :status, Ecto.Enum, values: [:starting, :active], default: :starting
    field :asked_at, :utc_datetime_usec
    field :home_gen, :integer
    field :wish_gen, :integer
    timestamps()
  end
end
