defmodule Ontic.Events.Subscription do
  @moduledoc """
  What one chat, thread or worker wants to hear of a source (ontic.events.subscribe). It is
  `starting` until a whole read has passed, so nothing from before it counts, then `active`.
  `paused` hears nothing and begins again as `starting`. `ended` keeps its reason and stays.
  One that is paused because its place moved to the other domain has that as its `end_reason`.
  Without `created_by_session_id` the owner made it. `wish_id` is all that a linked machine that
  reads for it knows of it, and a new one each time it starts. Until `muted_until` it stays and
  tells nothing. At `expires_at` it ends, once what it heard before is told. With `crossing` the
  owner, warned, lets a work login wake a personal place. `echoes` counts the posts of the login
  itself since the last start, which woke nobody.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "event_subscriptions" do
    belongs_to :source, Ontic.Events.Source
    field :target_type, Ecto.Enum, values: [:agent, :thread, :worker]
    field :target_id, :string
    field :created_by_session_id, Ecto.UUID
    field :filter, :map
    field :wish_id, Ecto.UUID
    field :status, Ecto.Enum, values: [:starting, :active, :paused, :ended], default: :starting
    field :end_reason, :string
    field :ended_at, :utc_datetime_usec
    field :muted_until, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    field :crossing, :boolean, default: false
    field :echoes, :integer, default: 0
    timestamps()
  end
end
