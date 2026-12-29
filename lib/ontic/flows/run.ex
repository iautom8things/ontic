defmodule Ontic.Flows.Run do
  @moduledoc """
  Durable Postgres state for a multi-stage Oban-backed orchestration run
  (`Ontic.Flows`).

  Holds the run's execution mode (`:sequential`, `:parallel`, or
  `:fan_out_join`), lifecycle status, current stage cursor, immutable
  definition snapshot, secret-screened accumulated stage context, and optional
  parent thread/session references for completion wakes.
  """
  use Ontic, :schema

  import Ecto.Changeset

  alias Ontic.Flows.Step

  @type mode :: :sequential | :parallel | :fan_out_join
  @type status :: :queued | :running | :completed | :failed | :cancelled
  @type t :: %__MODULE__{}

  @modes [:sequential, :parallel, :fan_out_join]
  @statuses [:queued, :running, :completed, :failed, :cancelled]
  @active_statuses [:queued, :running]
  @terminal_statuses [:completed, :failed, :cancelled]
  @domains [:work, :personal]

  schema "flow_runs" do
    field :project_id, Ecto.UUID
    field :parent_thread_id, Ecto.UUID
    field :parent_session_id, Ecto.UUID
    field :domain, Ecto.Enum, values: @domains
    field :title, :string
    field :mode, Ecto.Enum, values: @modes
    field :status, Ecto.Enum, values: @statuses, default: :queued
    field :definition, :map, default: %{}
    field :context, :map, default: %{}
    field :current_stage, :integer, default: 0
    field :error, :string
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec

    has_many :steps, Step, foreign_key: :flow_run_id

    timestamps()
  end

  @doc "Supported execution modes."
  @spec modes() :: [mode()]
  def modes, do: @modes

  @doc "Supported lifecycle statuses."
  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @doc "Non-terminal statuses that still require orchestration."
  @spec active_statuses() :: [status()]
  def active_statuses, do: @active_statuses

  @doc "Whether a flow run has reached a terminal status."
  @spec terminal?(t() | status()) :: boolean()
  def terminal?(%__MODULE__{status: status}), do: status in @terminal_statuses
  def terminal?(status) when is_atom(status), do: status in @terminal_statuses

  @doc "What the run is for, as its starter said, or nil."
  @spec goal(t()) :: String.t() | nil
  def goal(%__MODULE__{definition: %{"goal" => goal}}), do: goal
  def goal(%__MODULE__{}), do: nil

  @doc "What each step is for, by step name, for the steps that say so."
  @spec step_goals(t()) :: %{String.t() => String.t()}
  def step_goals(%__MODULE__{definition: %{"steps" => steps}}) when is_list(steps),
    do:
      for(
        %{"name" => name, "goal" => goal} <- steps,
        is_binary(goal),
        into: %{},
        do: {name, goal}
      )

  def step_goals(%__MODULE__{}), do: %{}

  @doc "Changeset for creating or updating a flow run."
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(%__MODULE__{} = run, attrs) do
    run
    |> cast(attrs, [
      :project_id,
      :parent_thread_id,
      :parent_session_id,
      :domain,
      :title,
      :mode,
      :status,
      :definition,
      :context,
      :current_stage,
      :error,
      :started_at,
      :finished_at
    ])
    |> validate_required([:title, :mode, :status])
    |> validate_length(:title, min: 1, max: 200)
    |> validate_number(:current_stage, greater_than_or_equal_to: 0)
  end
end
