defmodule Ontic.Repo.Sqlite.Migrations.AddPlaceToThreads do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("ALTER TABLE threads ADD COLUMN folder TEXT")
    execute("ALTER TABLE threads ADD COLUMN carry_from_id TEXT")
  end

  def down do
    execute("ALTER TABLE threads DROP COLUMN carry_from_id")
    execute("ALTER TABLE threads DROP COLUMN folder")
  end
end
