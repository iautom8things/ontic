defmodule Ontic.Jobs.EvalTrial do
  @moduledoc """
  One trial of an experiment (`Ontic.Evals.TrialRunner`). The queue `evals` says how many run at
  once. The trial's row decides whether anything runs: the job of a trial that is gone or over
  does nothing.
  """
  use Oban.Worker,
    queue: :evals,
    max_attempts: 5,
    unique: [keys: [:trial_id], states: :incomplete, period: :infinity]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"trial_id" => id}}), do: Ontic.Evals.TrialRunner.perform(id)
end
