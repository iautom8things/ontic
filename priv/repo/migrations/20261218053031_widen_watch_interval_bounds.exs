defmodule Ontic.Repo.Migrations.WidenWatchIntervalBounds do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"

    execute """
    ALTER TABLE watches
      DROP CONSTRAINT watches_interval_seconds,
      DROP CONSTRAINT watches_max_interval_seconds,
      ADD CONSTRAINT watches_interval_seconds CHECK (
        (kind <> 'interval' AND interval_seconds IS NULL) OR
        (kind = 'interval' AND interval_seconds IS NOT NULL AND interval_seconds >= 15)
      ) NOT VALID,
      ADD CONSTRAINT watches_max_interval_seconds CHECK (
        max_interval_seconds BETWEEN 15 AND 3600
      ) NOT VALID
    """

    execute "ALTER TABLE watches VALIDATE CONSTRAINT watches_interval_seconds"
    execute "ALTER TABLE watches VALIDATE CONSTRAINT watches_max_interval_seconds"
  end

  def down do
    execute "SET LOCAL lock_timeout = '2s'"
    execute "LOCK TABLE watches IN SHARE ROW EXCLUSIVE MODE"

    execute """
    DO $$
    BEGIN
      IF EXISTS (
        SELECT 1 FROM watches
        WHERE (kind = 'interval' AND interval_seconds < 60)
           OR max_interval_seconds < 60
      ) THEN
        RAISE EXCEPTION 'Cannot roll back while watches with intervals under 60s exist';
      END IF;
    END $$;
    """

    execute """
    ALTER TABLE watches
      DROP CONSTRAINT watches_interval_seconds,
      DROP CONSTRAINT watches_max_interval_seconds,
      ADD CONSTRAINT watches_interval_seconds CHECK (
        (kind <> 'interval' AND interval_seconds IS NULL) OR
        (kind = 'interval' AND interval_seconds IS NOT NULL AND interval_seconds >= 60)
      ),
      ADD CONSTRAINT watches_max_interval_seconds CHECK (
        max_interval_seconds BETWEEN 60 AND 3600
      )
    """
  end
end
