defmodule Ontic.Repo.Sqlite.Migrations.AddPinnedAtToAgents do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute("ALTER TABLE agents ADD COLUMN pinned_at TEXT")
  def down, do: execute("ALTER TABLE agents DROP COLUMN pinned_at")
end
