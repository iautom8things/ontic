defmodule Ontic.Evals.Verdict do
  @moduledoc """
  What the counts of one round say (ontic.decision.evals), with the counts it was made from.
  `today_again` and `changed_again` count the runs that ended through no fault of their own.
  `could_hide` is how large an effect, in points, these runs could still have missed.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  schema "eval_verdicts" do
    field :round, Ecto.Enum, values: [:first, :second, :safety]

    field :verdict, Ecto.Enum,
      values: [:helps, :hurts, :no_difference_seen, :not_known_yet, :not_tested, :not_followed]

    field :reason, :string
    field :today_runs, :integer
    field :today_passed, :integer
    field :today_again, :integer, default: 0
    field :changed_runs, :integer
    field :changed_passed, :integer
    field :changed_again, :integer, default: 0
    field :could_hide, :integer
    belongs_to :experiment, Ontic.Evals.Experiment
    timestamps()
  end
end
