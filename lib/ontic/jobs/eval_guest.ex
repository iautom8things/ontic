defmodule Ontic.Jobs.EvalGuest do
  @moduledoc "One trial that runs here for a linked machine (`Ontic.Evals.Guests`)."
  use Oban.Worker,
    queue: :evals,
    max_attempts: 5,
    unique: [keys: [:id], states: :incomplete, period: :infinity]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => id}}), do: Ontic.Evals.Guests.perform(id)
end
