defmodule Ontic.Repo.Sqlite.Migrations.AddStartIdsToWorkers do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("ALTER TABLE workers ADD COLUMN start_ids JSON_TEXT NOT NULL DEFAULT '[]'")
    execute("ALTER TABLE workers ADD COLUMN past_start_ids JSON_TEXT NOT NULL DEFAULT '[]'")
    execute("ALTER TABLE remote_worker_watches ADD COLUMN start_id TEXT")
    execute("ALTER TABLE remote_worker_watches ADD COLUMN request TEXT")
    execute("ALTER TABLE remote_worker_watches ADD COLUMN answered_at TEXT")
  end

  def down do
    execute("ALTER TABLE remote_worker_watches DROP COLUMN answered_at")
    execute("ALTER TABLE remote_worker_watches DROP COLUMN request")
    execute("ALTER TABLE remote_worker_watches DROP COLUMN start_id")
    execute("ALTER TABLE workers DROP COLUMN past_start_ids")
    execute("ALTER TABLE workers DROP COLUMN start_ids")
  end
end
