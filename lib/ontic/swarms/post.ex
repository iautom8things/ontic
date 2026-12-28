defmodule Ontic.Swarms.Post do
  @moduledoc """
  One post on a swarm's board, by its number there (ontic.swarms.records). `by` says
  whether a member, the owner or Ontic itself wrote it. Its text was checked for
  secrets before it was saved. `shows` holds what `Ontic.Swarms.Shows` found for it, or nil.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "swarm_posts" do
    field :swarm_id, Ecto.UUID
    field :n, :integer
    field :by, Ecto.Enum, values: [:member, :owner, :ontic]
    field :member_id, Ecto.UUID
    field :text, :string
    field :shows, :map
    timestamps(updated_at: false)
  end
end
