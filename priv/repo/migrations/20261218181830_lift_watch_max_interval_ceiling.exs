defmodule Ontic.Repo.Migrations.LiftWatchMaxIntervalCeiling do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"

    execute """
    ALTER TABLE watches
      DROP CONSTRAINT watches_max_interval_seconds,
      ADD CONSTRAINT watches_max_interval_seconds CHECK (
        max_interval_seconds >= 15
      ) NOT VALID
    """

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
        WHERE max_interval_seconds > 3600
      ) THEN
        RAISE EXCEPTION 'Cannot roll back while watches with max_interval_seconds over 3600s exist';
      END IF;
    END $$;
    """

    execute """
    ALTER TABLE watches
      DROP CONSTRAINT watches_max_interval_seconds,
      ADD CONSTRAINT watches_max_interval_seconds CHECK (
        max_interval_seconds BETWEEN 15 AND 3600
      )
    """
  end
end
