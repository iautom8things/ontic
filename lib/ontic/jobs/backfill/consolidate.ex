defmodule Ontic.Jobs.Backfill.Consolidate do
  @moduledoc """
  Runs once per run, after the merge and on no schedule: it proposes node
  merges in the run's one digest and changes no node and no fact
  (ontic.backfill.consolidate_once_proposes, 04c boundary 2). Enqueued
  again for a run it finished, it does nothing; after a Retry clears the
  run's finished_at, it writes the run's digest again
  (`Ontic.Backfill.Digest.consolidate/1`).
  """
  use Oban.Worker,
    queue: :backfill,
    max_attempts: 5,
    unique: [keys: [:run_id], states: [:available, :scheduled, :retryable], period: :infinity]

  alias Ontic.Backfill.{Digest, Run}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => run_id}}) do
    case Ontic.Repo.get(Run, run_id) do
      nil ->
        :ok

      run ->
        {:ok, _item} = Digest.consolidate(run)
        :ok
    end
  end
end
