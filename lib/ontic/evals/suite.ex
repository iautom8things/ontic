defmodule Ontic.Evals.Suite do
  @moduledoc """
  A folder of tasks as it was when an experiment was made from it (ontic.decision.evals).
  `digest` covers every file of the folder, so a changed folder is a new suite.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "eval_suites" do
    field :name, :string
    field :folder, Ontic.Evals.FolderPath
    field :digest, :string
    has_many :tasks, Ontic.Evals.Task
    timestamps()
  end
end
