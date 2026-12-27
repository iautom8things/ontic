defmodule Ontic.Swarms.Mention do
  @moduledoc """
  One member that a post wakes (ontic.swarms.records), written in the transaction of
  the post together with the job that wakes.

  `named` is false when the post named nobody and so wakes the coordinator. `depth`
  is the round it belongs to. `state` is `waiting` until the member's inbox has it
  (`woken`). A mention beyond the last round is `too_deep`, one of a swarm or worker
  that was over by then is `skipped`, and one that nothing could deliver is `failed`,
  with the reason.
  """
  use Ontic, :schema

  @type state :: :waiting | :woken | :too_deep | :skipped | :failed
  @type t :: %__MODULE__{}

  schema "swarm_mentions" do
    field :post_id, Ecto.UUID
    field :member_id, Ecto.UUID
    field :named, :boolean, default: true
    field :depth, :integer

    field :state, Ecto.Enum,
      values: [:waiting, :woken, :too_deep, :skipped, :failed],
      default: :waiting

    field :reason, :string
    timestamps()
  end
end
