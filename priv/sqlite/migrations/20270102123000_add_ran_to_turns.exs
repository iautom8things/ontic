defmodule Ontic.Repo.Sqlite.Migrations.AddRanToTurns do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "turns" ADD COLUMN "ran" JSON_TEXT))
  def down, do: execute(~s(ALTER TABLE "turns" DROP COLUMN "ran"))
end
