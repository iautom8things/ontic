defmodule Ontic.Workers.Promise do
  @moduledoc """
  A general agent/PM commitment (promise) that outlives chat scrollback and
  session restarts: "I'll verify CI after deploy", "I'll follow up on Jira X".

  Stored unaudited like `pm_commitments` and `watches`; every free-text field
  (`summary`, `next_action`, `resolution`) is screened through `Ontic.Secrets`
  before writing.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  @wake_triggers [:worker_done, :pr_event, :decision_answered, :watch, :manual]
  @statuses [:open, :blocked, :done, :cancelled]

  schema "agent_promises" do
    field :project_id, Ecto.UUID
    field :thread_id, Ecto.UUID
    field :session_id, Ecto.UUID
    field :agent_id, Ecto.UUID
    field :domain, Ecto.Enum, values: [:work, :personal], default: :work
    field :summary, :string
    field :next_action, :string
    field :wake_trigger, Ecto.Enum, values: @wake_triggers, default: :manual
    field :status, Ecto.Enum, values: @statuses, default: :open
    field :resolution, :string
    field :due_at, :utc_datetime_usec
    field :reminded_at, :utc_datetime_usec
    field :resolved_at, :utc_datetime_usec
    timestamps()
  end

  @doc "Allowed wake triggers for a promise."
  @spec wake_triggers() :: [atom()]
  def wake_triggers, do: @wake_triggers

  @doc "Allowed statuses for a promise."
  @spec statuses() :: [atom()]
  def statuses, do: @statuses
end
