defmodule Ontic.Repo.Sqlite.Migrations.AddPlanToTurns do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "turns" ADD COLUMN "plan" JSON_TEXT_LIST))
  def down, do: execute(~s(ALTER TABLE "turns" DROP COLUMN "plan"))
end
