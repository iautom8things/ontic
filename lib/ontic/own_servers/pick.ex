defmodule Ontic.OwnServers.Pick do
  @moduledoc "One pick of the owner on `Ontic.OwnServers`: a thing, on or off."
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    system_only: [:kind, :thing_id],
    topics: ["own_servers"]

  @type t :: %__MODULE__{}

  schema "own_server_picks" do
    field :kind, Ecto.Enum, values: [:all, :agent, :thread, :worker, :helper]
    field :thing_id, :string
    field :enabled, :boolean
    timestamps()
  end
end
