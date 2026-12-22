defmodule Ontic.Jobs.Backfill.Merge do
  @moduledoc """
  Commits a run's candidates as facts once every chunk has finished
  (`Ontic.Backfill.Merge`), then enqueues Consolidate. Running it again
  over candidates it already committed writes nothing, and on a run that
  has finished it leaves the run's status alone: only a Retry, which clears
  finished_at, sends the run through Consolidate again.
  """
  use Oban.Worker,
    queue: :backfill,
    max_attempts: 5,
    unique: [keys: [:run_id], states: [:available, :scheduled, :retryable], period: :infinity]

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Repo}
  alias Ontic.Backfill.Run
  alias Ontic.Jobs.Backfill.Consolidate

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => run_id}}) do
    case Repo.get(Run, run_id) do
      nil ->
        :ok

      run ->
        merging!(run, [])
        {:ok, _stats} = Ontic.Backfill.Merge.run(run)

        if merging!(run, merged_at: DateTime.utc_now()) == 1,
          do: Oban.insert!(Consolidate.new(%{"run_id" => run.id}))

        :ok
    end
  end

  # Marks the run merging, unless it has finished or its next pass is
  # starting: one conditional update, so a merge that ends after
  # Consolidate never moves a done run back, and a stale one never
  # overwrites a start.
  defp merging!(run, changes) do
    {:ok, {_change, n}} =
      Ledger.transact({:backfill, run.id}, "Merging the backfill's candidates", fn _change ->
        {n, _} =
          Repo.update_all(
            from(r in Run,
              where: r.id == ^run.id and is_nil(r.finished_at) and r.status != :starting
            ),
            set: [status: :merging, updated_at: DateTime.utc_now()] ++ changes
          )

        {:ok, n}
      end)

    n
  end
end
