defmodule Ontic.Jobs.Backfill.Start do
  @moduledoc """
  Starts a run `Ontic.Backfill.start/1` inserted as starting: reads the
  archive, inserts the chunks, enqueues their jobs and moves the run on
  (`Ontic.Backfill.begin/1`, ontic.backfill.start_runs_as_job). It runs
  off the page, so a closed tab or a sleeping phone stops nothing, and
  one per run is waiting at a time.

  It runs on the default queue, so it never waits behind another run's
  extractor turns on the backfill queue. Begin leaves a run that has moved
  on alone, so a retried job, or one Lifeline rescues after the node
  stopped mid-read, starts over and inserts nothing twice. Lifeline's
  rescue_after (90 minutes) is far longer than a full read takes (about
  two seconds for a 250 MB archive), so it never rescues a read that still
  runs. A read that
  fails leaves the run start_failed and cancels the job; a crash on the
  last attempt leaves it start_failed too, naming the error's kind, so the
  Backfill row offers Retry either way.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 3,
    unique: [keys: [:run_id], states: [:available, :scheduled, :retryable], period: :infinity]

  alias Ontic.Backfill

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"run_id" => run_id}} = job) do
    Backfill.begin(run_id)
  rescue
    error ->
      if job.attempt >= job.max_attempts,
        do:
          Backfill.start_failed(
            run_id,
            "The start stopped. " <> Ontic.Reason.words(error, "The start of an import")
          )

      reraise error, __STACKTRACE__
  end
end
