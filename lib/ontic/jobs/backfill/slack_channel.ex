defmodule Ontic.Jobs.Backfill.SlackChannel do
  @moduledoc """
  One approved Slack channel: its messages, fetched through mcpd, go to
  an extractor session that proposes candidates. Runs one attempt through `Ontic.Backfill.Work` on the backfill queue.
  At most one job per chunk is waiting or running at a time, so a Retry
  while a job is scheduled runs that job instead of a second one.
  """
  use Oban.Worker,
    queue: :backfill,
    max_attempts: 5,
    unique: [keys: [:chunk_id], states: :incomplete, period: :infinity]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"chunk_id" => chunk_id}}),
    do: Ontic.Backfill.Work.perform(chunk_id)
end
