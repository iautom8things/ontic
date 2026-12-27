defmodule Ontic.Swarms.Swarm do
  @moduledoc """
  One swarm (ontic.swarms.records): its goal, its one domain, how it ended and with
  which summary. `limit_reached` counts how often its posts ran into the round limit.
  """
  use Ontic, :schema

  @type status :: :running | :finished | :stopped
  @type t :: %__MODULE__{}

  schema "swarms" do
    field :goal, :string
    field :status, Ecto.Enum, values: [:running, :finished, :stopped], default: :running
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :project_id, Ecto.UUID
    field :summary, :string
    field :limit_reached, :integer, default: 0
    field :ended_at, :utc_datetime_usec
    timestamps()
  end
end
