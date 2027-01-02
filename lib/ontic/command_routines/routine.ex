defmodule Ontic.CommandRoutines.Routine do
  @moduledoc """
  A command routine (ontic.command_routines): a script Ontic runs on the
  wall-clock cadence of `cron`, or only when somebody starts it when `cron` is
  nil. `agent_id` hears what it says; nil is the owner, on Home.

  `environment` is the text as typed, read by
  `Ontic.CommandRoutines.Environment`. `failing_since` and `failed_runs` are the
  current streak of failures, `missed_runs` the scheduled runs in a row that never
  ran, and `told_digest` stands for the last text told, so the same text and the
  same streak are told once. `last_success_at` is the start of the last good run,
  so a script that asks what is new since then has no gap. `deleted_at` marks a
  delete Undo can still take back. Unaudited, like watches.
  """
  use Ontic, :schema

  alias Ontic.CommandRoutines.Limits
  alias Ontic.Schedules.Cadence

  @type t :: %__MODULE__{}

  schema "command_routines" do
    field :name, :string
    field :script, :string, redact: true
    field :folder, :string, default: "~"
    field :environment, :string, default: "", redact: true
    field :cron, :string
    field :time_limit_minutes, :integer, default: Limits.time_limit_minutes()
    field :retries, :integer, default: Limits.retries()
    field :retry_minutes, :integer, default: Limits.retry_minutes()
    field :agent_id, Ecto.UUID
    field :instruction, :string
    field :delivery, Ecto.Enum, values: [:own_thread, :main_chat], default: :own_thread
    field :thread_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :enabled, :boolean, default: true
    field :paused_by, :string
    field :pause_note, :string
    field :next_run_at, :utc_datetime_usec
    # Runs begun, tests apart, since it was made or since `runs_since`.
    field :runs_count, :integer, default: 0
    field :runs_since, :utc_datetime_usec
    field :last_success_at, :utc_datetime_usec
    field :failing_since, :utc_datetime_usec
    field :failed_runs, :integer, default: 0
    field :missed_runs, :integer, default: 0
    field :failure_told_at, :utc_datetime_usec
    field :failure_seen_at, :utc_datetime_usec
    field :told_digest, :string
    field :told_at, :utc_datetime_usec
    field :proposed_by_agent_id, Ecto.UUID
    field :deleted_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The path of the routine's own page."
  @spec path(t()) :: String.t()
  def path(%__MODULE__{id: id}), do: "/schedules/commands/" <> id

  @doc "When it runs, in words: \"Daily at 04:47\", or \"Only when started\" without a cron."
  @spec cadence(t()) :: String.t()
  def cadence(%__MODULE__{cron: nil}), do: "Only when started"
  def cadence(%__MODULE__{cron: cron}), do: Cadence.phrase(cron)
end
