defmodule Ontic.Watches.Watch do
  @moduledoc """
  One watch (ontic.tools.watches): a later wake for the session that set
  it, as a `timer` that runs once or an `interval` that repeats until stopped or a configured limit. Its target is where that session lives: an `agent`
  (a chat agent's own chat, by agent id), a `thread` (a project thread, by
  thread id) or a `worker` (by ticket ref), so a wake reaches the target's
  newest session even after the one that set it ended.

  Statuses: `paused` awaits Keep or Stop, `active` waits for `next_run_at`; `done` ran its last run,
  `cancelled` was cancelled or replaced, `expired` passed `expires_at`,
  and `failed` could not deliver four times running. `end_reason` says
  which. Unaudited, like sessions: it holds a label, a stop condition and
  timing, never a prompt.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  @statuses [:active, :paused, :done, :cancelled, :expired, :failed]
  @end_reasons [
    :max_runs,
    :expired,
    :cancelled,
    :replaced,
    :ended_by_owner,
    :worker_stopped,
    :worker_merged,
    :worktree_removed,
    :thread_archived,
    :errors
  ]

  schema "watches" do
    field :project_id, Ecto.UUID
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :kind, Ecto.Enum, values: [:timer, :interval]
    field :status, Ecto.Enum, values: @statuses, default: :active
    field :target_type, Ecto.Enum, values: [:agent, :worker, :thread]
    field :target_id, :string
    field :created_by_agent_id, Ecto.UUID
    field :created_by_session_id, Ecto.UUID
    field :dedupe_key, :string
    field :quiet_since, :utc_datetime_usec
    field :quiet_streak, :integer, default: 0
    field :changed_run, :integer, default: 0
    # Nothing sets :quota any more. A row an older release held still reads.
    field :held, Ecto.Enum, values: [:quota, :budget]
    field :budget_until, :utc_datetime_usec
    field :budget_count, :integer, default: 0
    field :reserved, :boolean, default: false
    field :max_runs, :integer
    field :runs_count, :integer, default: 0
    field :interval_seconds, :integer
    field :backoff, Ecto.Enum, values: [none: "none", x1_5: "1.5x", x2: "2x"], default: :none
    field :max_interval_seconds, :integer, default: 3600
    field :expires_at, :utc_datetime_usec
    field :next_run_at, :utc_datetime_usec
    field :last_run_at, :utc_datetime_usec
    field :ended_at, :utc_datetime_usec
    field :end_reason, Ontic.Compat.LegacyOwner, values: @end_reasons
    field :consecutive_errors, :integer, default: 0
    field :label, :string
    field :prompt, :string
    field :stop_condition, :string
    timestamps()
  end

  @doc "The reasons a watch ends for."
  @spec end_reasons() :: [atom()]
  def end_reasons, do: @end_reasons
end
