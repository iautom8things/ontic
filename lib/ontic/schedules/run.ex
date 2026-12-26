defmodule Ontic.Schedules.Run do
  @moduledoc """
  One run of a routine (ontic.schedules): `scheduled` for a slot of its
  cadence (`scheduled_for`) or `manual` for Run now. `sent` handed the
  prompt to the agent under `message_id`, `failed` could not, and
  `skipped` did not try, with the reason in `error`: a profile that is off, or a
  Mac that was off past the slot. The thread's own presence shows the
  turn that follows, so a run has no running state. Each routine keeps
  its newest 20.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "schedule_runs" do
    field :schedule_id, Ecto.UUID
    field :trigger, Ecto.Enum, values: [:scheduled, :manual]
    field :scheduled_for, :utc_datetime_usec
    field :status, Ecto.Enum, values: [:sent, :failed, :skipped]
    field :message_id, :string
    field :thread_id, Ecto.UUID
    field :session_id, Ecto.UUID
    field :error, :string
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The stable message id run `id`'s prompt goes under, so a retried tick starts one turn."
  @spec message_id(String.t()) :: String.t()
  def message_id(id), do: "sched-" <> id
end
