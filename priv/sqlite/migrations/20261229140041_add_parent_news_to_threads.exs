defmodule Ontic.Repo.Sqlite.Migrations.AddParentNewsToThreads do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute("ALTER TABLE threads ADD COLUMN parent_news TEXT")
  def down, do: execute("ALTER TABLE threads DROP COLUMN parent_news")
end
