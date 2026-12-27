defmodule Ontic.Repo.Sqlite.Migrations.KeepWatchingLinkedWorkers do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("ALTER TABLE remote_worker_watches ADD COLUMN told TEXT")
    execute("ALTER TABLE remote_worker_watches ADD COLUMN stop_asked_at TEXT")
  end

  def down do
    execute("ALTER TABLE remote_worker_watches DROP COLUMN stop_asked_at")
    execute("ALTER TABLE remote_worker_watches DROP COLUMN told")
  end
end
