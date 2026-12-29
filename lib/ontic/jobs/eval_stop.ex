defmodule Ontic.Jobs.EvalStop do
  @moduledoc """
  A stop for trials on a linked machine (`Ontic.Evals.Elsewhere`). It waits until that machine
  took it, or is no longer linked.
  """
  use Oban.Worker, queue: :watches, max_attempts: 20

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"machine" => machine, "experiment_id" => id, "ids" => ids}}),
    do: Ontic.Evals.Elsewhere.stop(machine, id, ids)
end
