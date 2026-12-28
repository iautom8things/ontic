defmodule Ontic.Swarms.Member do
  @moduledoc """
  One member of a swarm by its handle, without the @ (ontic.swarms.records).

  The target is what a wake reaches (`t:Ontic.Watches.target/0`): the ref of a
  worker, or for the coordinator also its thread or chat agent. A worker that is
  being started has no `target_id` yet. `read_to` is the number of the last post it
  has read. `peer` names the linked machine it runs on, or is nil when it runs here.
  """
  use Ontic, :schema

  @type role :: :coordinator | :author | :reviewer
  @type t :: %__MODULE__{}

  schema "swarm_members" do
    field :swarm_id, Ecto.UUID
    field :handle, :string
    field :role, Ecto.Enum, values: [:coordinator, :author, :reviewer]
    field :target_type, Ecto.Enum, values: [:thread, :agent, :worker]
    field :target_id, :string
    field :read_to, :integer, default: 0
    field :peer, :string
    timestamps()
  end
end
