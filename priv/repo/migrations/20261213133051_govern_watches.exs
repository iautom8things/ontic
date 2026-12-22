defmodule Ontic.Repo.Migrations.GovernWatches do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"

    alter table(:turns) do
      add :watch_id, references(:watches, on_delete: :nilify_all, validate: false)
      add :watch_run, :integer
    end

    alter table(:watches) do
      add :quiet_since, :utc_datetime_usec
      add :quiet_streak, :integer, null: false, default: 0
      add :changed_run, :integer, null: false, default: 0
      add :held, :text
      add :budget_until, :utc_datetime_usec
      add :budget_count, :integer, null: false, default: 0
      add :reserved, :boolean, null: false, default: false
    end

    execute """
    ALTER TABLE watches
      ALTER COLUMN max_runs DROP NOT NULL,
      ALTER COLUMN expires_at DROP NOT NULL,
      DROP CONSTRAINT watches_max_runs,
      DROP CONSTRAINT watches_status,
      ADD CONSTRAINT watches_positive_runs CHECK (max_runs > 0) NOT VALID,
      ADD CONSTRAINT watches_lifecycle CHECK (status IN ('active','paused','done','cancelled','expired','failed')) NOT VALID
    """
  end

  def down do
    execute "SET LOCAL lock_timeout = '2s'"
    execute "LOCK TABLE watches IN SHARE ROW EXCLUSIVE MODE"

    execute """
    DO $$
    BEGIN
      IF EXISTS (SELECT 1 FROM watches WHERE status = 'paused' OR max_runs IS NULL
                 OR expires_at IS NULL OR max_runs > 50) THEN
        RAISE EXCEPTION 'Cannot roll back while paused, unbounded or over-50-run watches exist';
      END IF;
    END $$;
    """

    execute """
    ALTER TABLE watches
      ALTER COLUMN max_runs SET NOT NULL,
      ALTER COLUMN expires_at SET NOT NULL,
      DROP CONSTRAINT watches_positive_runs,
      DROP CONSTRAINT watches_lifecycle,
      ADD CONSTRAINT watches_max_runs CHECK (max_runs BETWEEN 1 AND 50),
      ADD CONSTRAINT watches_status CHECK (status IN ('active','done','cancelled','expired','failed'))
    """

    alter table(:turns) do
      remove :watch_id
      remove :watch_run
    end

    alter table(:watches) do
      remove :quiet_since
      remove :quiet_streak
      remove :changed_run
      remove :held
      remove :budget_until
      remove :budget_count
      remove :reserved
    end
  end
end
