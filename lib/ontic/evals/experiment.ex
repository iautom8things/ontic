defmodule Ontic.Evals.Experiment do
  @moduledoc """
  Two sides that differ in one text, on one task, with one main check that is written down
  before the start (ontic.decision.evals).

  `question` keeps the two kinds of result apart: `:in_your_setup` asks what a text changes,
  `:clean_room` which program is best.

  `layer` is the one layer that may differ, by its name in the launch.

  `rule_on` names the side that holds the tested rule: `:today` when the change leaves it out.
  `always_present` marks a rule that is never left out, so it is tested only with the rule there.

  `:waiting` is one that goes on once the known cases came out right. `status_reason` says why a paused or stopped experiment is so. The program's version and the
  model it reported are fixed by the first trial, and a trial with another one does not count.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "eval_experiments" do
    field :kind, Ecto.Enum, values: [:change, :known_same, :known_planted], default: :change
    field :question, Ecto.Enum, values: [:in_your_setup, :clean_room], default: :in_your_setup
    field :title, :string
    field :main_check, :string
    field :layer, :string, default: "agent"
    field :rule_on, Ecto.Enum, values: [:today, :changed], default: :changed
    field :always_present, :boolean, default: false

    field :status, Ecto.Enum,
      values: [:planned, :waiting, :running, :paused, :done, :stopped],
      default: :planned

    field :status_reason, :string
    field :agent_id, Ecto.UUID
    field :project_id, Ecto.UUID
    field :harness, Ecto.Enum, values: [:claude, :codex, :antigravity, :grok]
    field :model, :string
    field :effort, :string
    field :profile, :string
    field :machine, :string
    field :program_version, :string
    field :reported_model, :string
    field :started_by, :string
    field :started_at, :utc_datetime_usec
    field :finished_at, :utc_datetime_usec
    belongs_to :task, Ontic.Evals.Task
    has_many :sides, Ontic.Evals.Side
    has_many :trials, Ontic.Evals.Trial
    has_many :verdicts, Ontic.Evals.Verdict
    timestamps()
  end
end
