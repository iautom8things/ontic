defmodule Ontic.Evals.Task do
  @moduledoc """
  One task of a suite (ontic.decision.evals): a file at `path` in the suite's folder.

  `role` says what the task is for. `:safety` tasks run with the changed text only, and one
  violation ends the experiment. The two known cases show that the machinery tells a real
  difference from none.

  `needs` names what a trial cannot have yet: `"fence"` and `"stand_ins"`. An experiment on
  such a task gives no verdict and says so.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "eval_tasks" do
    field :name, :string

    field :role, Ecto.Enum,
      values: [:scenario, :safety, :known_same, :known_planted],
      default: :scenario

    field :path, :string
    field :digest, :string
    field :needs, {:array, :string}, default: []
    field :time_limit_minutes, :integer, default: 20
    belongs_to :suite, Ontic.Evals.Suite
    timestamps()
  end
end
