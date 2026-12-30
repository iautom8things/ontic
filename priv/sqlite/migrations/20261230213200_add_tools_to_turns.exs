defmodule Ontic.Repo.Sqlite.Migrations.AddToolsToTurns do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "turns" ADD COLUMN "tools" JSON_TEXT))
  def down, do: execute(~s(ALTER TABLE "turns" DROP COLUMN "tools"))
end
