defmodule Ontic.Events.Reader do
  @moduledoc """
  A machine that has the login of a source kept here, and the login's name there
  (ontic.events.home). `missed` counts the questions in a row that it left without an answer, and
  `steady_since` says since when it answered each one (ontic.events.lead). `error` says why it
  cannot read, and `signed_out` that its login needs a person.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "event_readers" do
    belongs_to :source, Ontic.Events.Source
    field :machine, :string
    field :login, :string
    field :missed, :integer, default: 0
    field :steady_since, :utc_datetime_usec
    field :error, :string
    field :signed_out, :boolean, default: false
    timestamps()
  end
end
