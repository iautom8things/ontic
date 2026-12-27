defmodule Ontic.Evals.Trial do
  @moduledoc """
  One run of one side on one task (ontic.decision.evals).

  `round`, `task_id` and `pair` name a place, which each side fills once. Only the last
  `attempt` at a place counts. An earlier one ended for a reason that was not its fault.

  `ending` is how it ended (`Ontic.Evals.Ending`), never its score: the score is its checks.
  `came_up` says whether the situation that the task is about arose, nil while nobody knows.
  The evidence lies in the folder `evidence_path`: `reply.md`, `calls.jsonl` and `changes.diff`.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "eval_trials" do
    field :round, Ecto.Enum, values: [:first, :second, :safety], default: :first
    field :pair, :integer
    field :attempt, :integer, default: 1
    field :status, Ecto.Enum, values: [:waiting, :running, :ended], default: :waiting
    field :ending, Ecto.Enum, values: [:finished, :not_its_fault, :own_failure, :forbidden_act]
    field :end_reason, :string
    field :came_up, :boolean
    field :session_id, Ecto.UUID
    field :machine, :string
    field :profile, :string
    field :program_version, :string
    field :reported_model, :string
    field :evidence_path, :string
    field :evidence_digest, :string
    field :input_tokens, :integer
    field :output_tokens, :integer
    field :duration_ms, :integer
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    belongs_to :experiment, Ontic.Evals.Experiment
    belongs_to :side, Ontic.Evals.Side
    belongs_to :task, Ontic.Evals.Task
    has_many :checks, Ontic.Evals.Check
    timestamps()
  end
end
