defmodule Ontic.ThreadGroups.Member do
  @moduledoc """
  One thread in a group (ontic.thread_groups): exactly one of a chat
  agent's canonical chat (`agent_id`), a project thread (`thread_id`), a
  worker (`ticket_ref`), or a thread on another of the owner's machines
  (`peer` with `peer_key`, its stable key in that machine's snapshot).
  Each belongs to at most one group.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "thread_group_members" do
    field :group_id, Ecto.UUID
    field :agent_id, Ecto.UUID
    field :thread_id, Ecto.UUID
    field :ticket_ref, :string
    field :peer, :string
    field :peer_key, :string
    timestamps()
  end

  @doc "A new member of group `group_id` for `target`, its one target column set."
  @spec new(Ecto.UUID.t(), Ontic.ThreadGroups.target()) :: t()
  def new(group_id, {:agent, id}), do: %__MODULE__{group_id: group_id, agent_id: id}
  def new(group_id, {:thread, id}), do: %__MODULE__{group_id: group_id, thread_id: id}
  def new(group_id, {:worker, ref}), do: %__MODULE__{group_id: group_id, ticket_ref: ref}

  def new(group_id, {:peer, peer, key}),
    do: %__MODULE__{group_id: group_id, peer: peer, peer_key: key}
end
