defmodule Ontic.Repo.Sqlite.Migrations.AddAwayToThreads do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute("ALTER TABLE threads ADD COLUMN away JSON_TEXT")
  def down, do: execute("ALTER TABLE threads DROP COLUMN away")
end
