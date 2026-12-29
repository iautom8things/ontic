defmodule Ontic.OwnServers.Allowance do
  @moduledoc """
  One server the owner allowed with Allow in this thread, and the digest of how it was
  set up then (`Ontic.OwnServers.Digest`). `Ontic.OwnServers.Allowances` reads and
  writes it.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "own_server_allowances" do
    field :kind, Ecto.Enum, values: [:agent, :thread, :worker, :helper]
    field :thing_id, :string
    field :server, :string
    field :digest, :string
    timestamps()
  end
end
