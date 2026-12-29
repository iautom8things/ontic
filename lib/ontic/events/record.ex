defmodule Ontic.Events.Record do
  @moduledoc """
  An event Ontic has seen (ontic.events.records), once for its source and key. One that nobody
  wanted keeps its key and time alone. One that matched keeps what its reader gets, screened and
  clipped.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "event_records" do
    field :source_id, Ecto.UUID
    field :key, :string
    field :at, :utc_datetime_usec
    field :kind, :string
    field :resource, :string
    field :subject, :string
    field :actor, :string
    field :text, :string
    field :url, :string
    timestamps(updated_at: false)
  end
end
