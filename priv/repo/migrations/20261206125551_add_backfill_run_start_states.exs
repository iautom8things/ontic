defmodule Ontic.Repo.Migrations.AddBackfillRunStartStates do
  # Stage BF (ontic.backfill.start_runs_as_job). A run starts as starting
  # while its start job reads the archive, and lands start_failed with the
  # reason when the read fails, so Retry on the Backfill row can enqueue
  # the start job again. The reason never holds record text.
  use Ecto.Migration

  @old "status IN ('running', 'waiting', 'merging', 'done')"
  @new "status IN ('starting', 'start_failed', 'running', 'waiting', 'merging', 'done')"

  def up do
    alter table(:backfill_runs) do
      add :reason, :text
    end

    drop constraint(:backfill_runs, :backfill_runs_status)
    create constraint(:backfill_runs, :backfill_runs_status, check: @new)
  end

  def down do
    drop constraint(:backfill_runs, :backfill_runs_status)
    create constraint(:backfill_runs, :backfill_runs_status, check: @old)

    alter table(:backfill_runs) do
      remove :reason
    end
  end
end
