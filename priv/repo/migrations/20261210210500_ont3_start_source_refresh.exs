defmodule Ontic.Repo.Migrations.Ont3StartSourceRefresh do
  # ONT3. Queues the first Ontic.Jobs.SourceRefresh run, so source lists
  # approved before the job existed are refreshed without a new approval.
  # Each run queues the next, so this one row starts the chain. It skips
  # the insert when a run already waits, as the job's unique option does.
  use Ecto.Migration

  @worker "Ontic.Jobs.SourceRefresh"

  def up do
    execute("""
    INSERT INTO oban_jobs (state, queue, worker, args, max_attempts, scheduled_at)
    SELECT 'available', 'sources_refresh', '#{@worker}', '{"backoff": 1}'::jsonb, 1, now()
    WHERE EXISTS (
      SELECT 1 FROM source_lists WHERE status = 'approved'
    )
    AND NOT EXISTS (
      SELECT 1 FROM oban_jobs
      WHERE worker = '#{@worker}' AND state IN ('available', 'scheduled', 'retryable')
    )
    """)
  end

  def down do
    execute("""
    DELETE FROM oban_jobs
    WHERE worker = '#{@worker}' AND state IN ('available', 'scheduled', 'retryable')
    """)
  end
end
