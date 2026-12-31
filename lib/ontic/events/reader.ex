defmodule Ontic.Events.Reader do
  @moduledoc """
  A machine that has the login of a source kept here, and the login's name there
  (ontic.events.home).
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "event_readers" do
    belongs_to :source, Ontic.Events.Source
    field :machine, :string
    field :login, :string
    timestamps()
  end
end
