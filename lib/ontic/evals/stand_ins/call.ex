defmodule Ontic.Evals.StandIns.Call do
  @moduledoc """
  One call of one of Ontic's tools in a trial (`Ontic.Evals.StandIns`). The row is all that
  the call left: nothing ran.

  `outcome` says how it was answered. `:answered` came from the scenario or from the
  stand-in itself, `:refused` is an error an agent would get too, `:no_answer` means that
  nobody wrote down what this tool says here, and `:not_held` that the agent has no such tool.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "eval_stand_in_calls" do
    field :session_id, Ecto.UUID
    field :turn, :integer
    field :tool, :string
    field :arguments, :map, default: %{}
    field :outcome, Ecto.Enum, values: [:answered, :refused, :no_answer, :not_held]
    field :answer, :map, default: %{}
    timestamps()
  end
end
