defmodule Ontic.Repo.Sqlite.Migrations.AddStarterToThreads do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("ALTER TABLE threads ADD COLUMN started_by TEXT NOT NULL DEFAULT 'owner'")
    execute("ALTER TABLE threads ADD COLUMN parent_thread_id TEXT")
    execute("ALTER TABLE threads ADD COLUMN opener TEXT")
    execute("ALTER TABLE threads ADD COLUMN starter_name TEXT")
    execute("ALTER TABLE threads ADD COLUMN owner_last_wrote_at TEXT")

    execute(
      "CREATE INDEX sessions_helper_ended_at_idx ON sessions (ended_at) WHERE ((kind = 'helper') AND (status = 'ended'))"
    )
  end

  def down do
    execute("DROP INDEX sessions_helper_ended_at_idx")

    for column <- ~w(owner_last_wrote_at starter_name opener parent_thread_id started_by),
        do: execute("ALTER TABLE threads DROP COLUMN #{column}")
  end
end
