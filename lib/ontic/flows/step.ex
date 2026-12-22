defmodule Ontic.Flows.Step do
  @moduledoc """
  One durable execution step within an `Ontic.Flows.Run`.

  Each step belongs to a `stage_index`, carries its prompt, optional role and
  harness, tracks retry attempts (`attempt` / `max_attempts`), links to the
  spawned Ontic session/thread once dispatched, and persists its
  secret-screened `output` or `error` on completion.
  """
  use Ontic, :schema

  import Ecto.Changeset

  alias Ontic.Flows.Run

  @type status :: :pending | :running | :completed | :failed | :cancelled
  @type t :: %__MODULE__{}

  @statuses [:pending, :running, :completed, :failed, :cancelled]
  @terminal_statuses [:completed, :cancelled]

  schema "flow_steps" do
    belongs_to :flow_run, Run

    field :stage_index, :integer, default: 0
    field :name, :string
    field :role, :string
    field :prompt, :string
    field :harness, :string
    field :status, Ecto.Enum, values: @statuses, default: :pending
    field :session_id, Ecto.UUID
    field :thread_id, Ecto.UUID
    field :output, :string
    field :error, :string
    field :attempt, :integer, default: 0
    field :max_attempts, :integer, default: 2
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec

    timestamps()
  end

  @doc "Supported step statuses."
  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @doc "Whether the step is in a terminal state that needs no further action."
  @spec terminal?(t() | status()) :: boolean()
  def terminal?(%__MODULE__{status: status}), do: status in @terminal_statuses
  def terminal?(status) when is_atom(status), do: status in @terminal_statuses

  @doc "Whether a failed step has remaining retry attempts."
  @spec retryable?(t()) :: boolean()
  def retryable?(%__MODULE__{status: :failed, attempt: attempt, max_attempts: max_attempts}),
    do: attempt < max_attempts

  def retryable?(%__MODULE__{}), do: false

  @doc "Whether a failed step has exhausted its retry budget."
  @spec exhausted?(t()) :: boolean()
  def exhausted?(%__MODULE__{status: :failed, attempt: attempt, max_attempts: max_attempts}),
    do: attempt >= max_attempts

  def exhausted?(%__MODULE__{}), do: false

  @doc "Changeset for creating or updating a flow step."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = step, attrs) do
    step
    |> cast(attrs, [
      :flow_run_id,
      :stage_index,
      :name,
      :role,
      :prompt,
      :harness,
      :status,
      :session_id,
      :thread_id,
      :output,
      :error,
      :attempt,
      :max_attempts,
      :started_at,
      :finished_at
    ])
    |> validate_required([:flow_run_id, :stage_index, :name, :prompt, :status])
    |> validate_length(:name, min: 1, max: 120)
    |> validate_number(:stage_index, greater_than_or_equal_to: 0)
    |> validate_number(:attempt, greater_than_or_equal_to: 0)
    |> validate_number(:max_attempts, greater_than_or_equal_to: 1, less_than_or_equal_to: 10)
  end
end
