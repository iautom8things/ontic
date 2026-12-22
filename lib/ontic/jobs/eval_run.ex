defmodule Ontic.Jobs.EvalRun do
  @moduledoc """
  One eval run, driven by `Ontic.Evals.Runner` (ontic.evals). `Ontic.Evals.run/3`
  enqueues it in the change that writes the run. At most one job per run is
  waiting or running. When Ontic restarts mid-run, Recovery ends the eval
  session as host_restarted and Oban's Lifeline makes the job available
  again; that second attempt fails the run and never resumes it.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [keys: [:run_id], states: :incomplete, period: :infinity]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => run_id}, attempt: attempt}),
    do: Ontic.Evals.Runner.perform(run_id, attempt)
end
