defmodule Ontic.Pending.Item do
  @moduledoc """
  Something waiting on the owner: a report, a conflict, a proposal, a hold, an
  agent's change. An item stays open until they act on it, however old it
  gets, and settling it records the change that settled it.

  `refs` points at what the item is about (ids and version numbers, string
  keys), and `offers` names the one-tap actions it carries, such as
  `restore` or `override`.
  """
  use Ontic, :schema

  # refs can carry an agent's words (a thread_move's reason), which the
  # writer screens through Ledger.transact/4's :texts.
  use Ontic.Ledger.Schema,
    agent_writable: [:summary, :receipt, :refs],
    system_only: [:kind, :status, :offers],
    topics: [:project, "attention"]

  @type t :: %__MODULE__{}

  @kinds [
    :report,
    :conflict,
    :proposal,
    :digest,
    :hold,
    :quota_turn,
    :agent_changed,
    :handover_step,
    :grade_run,
    :unguarded_session,
    :protocol_drift,
    :message_loop,
    :thread_move
  ]

  schema "pending_items" do
    field :kind, Ecto.Enum, values: @kinds
    field :status, Ecto.Enum, values: [:open, :settled], default: :open
    field :summary, :string
    field :refs, :map, default: %{}
    field :offers, {:array, :string}, default: []
    field :agent_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :receipt, :string
    field :settled_change_id, Ecto.UUID
    field :settled_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The item kinds."
  def kinds, do: @kinds
end
