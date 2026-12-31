defmodule Ontic.Sentry.Question do
  @moduledoc """
  One question to the agent that leads the project, about up to twelve incidents
  (ontic.sentry.rows). It is used once. What became of it stays, so a second copy of an answer gets
  the same reply.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "sentry_asks" do
    field :link_id, Ecto.UUID
    field :code, :string
    field :home_machine, :string
    field :home_gen, :integer
    field :to_ref, :map, default: %{}
    field :assign, :map, default: %{}
    field :incidents, {:array, :map}, default: []
    field :about, :map, default: %{}
    field :sent_at, :utc_datetime_usec
    field :reminded_at, :utc_datetime_usec
    field :remind_at, :utc_datetime_usec
    field :ticket_at, :utc_datetime_usec
    field :consumed_at, :utc_datetime_usec
    field :void_at, :utc_datetime_usec
    field :void_reason, :string
    field :answer, :map
    field :outcome, :map
    timestamps()
  end
end
