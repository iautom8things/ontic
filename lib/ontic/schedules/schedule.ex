defmodule Ontic.Schedules.Schedule do
  @moduledoc """
  One of the owner's routines (ontic.schedules): a prompt `agent_id` gets on
  the wall-clock cadence of `cron`, a five-field expression read in this
  Mac's zone by `Ontic.Schedules.Cadence`. `cron` is the only record of
  the cadence: the preset a page shows is read from it.

  `delivery` is `own_thread`, one thread named after the routine that
  every run reuses (`thread_id`), or `main_chat`, the agent's own chat.
  `next_run_at` is nil while it is paused. `deleted_at` marks a delete
  Undo can still take back; Reconcile prunes it a day later. Unaudited,
  like watches.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "schedules" do
    field :name, :string
    field :prompt, :string
    field :agent_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :cron, :string
    field :delivery, Ecto.Enum, values: [:own_thread, :main_chat], default: :own_thread
    field :enabled, :boolean, default: true
    field :next_run_at, :utc_datetime_usec
    # Prompts handed over, since it was made or since `runs_since`.
    field :runs_count, :integer, default: 0
    field :runs_since, :utc_datetime_usec
    field :thread_id, Ecto.UUID
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end

  @doc "Whether the routine waits for its next slot: enabled and not deleted."
  @spec waiting?(t()) :: boolean()
  def waiting?(%__MODULE__{enabled: enabled, deleted_at: deleted_at}),
    do: enabled and is_nil(deleted_at)
end
