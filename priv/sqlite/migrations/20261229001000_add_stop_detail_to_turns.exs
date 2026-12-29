defmodule Ontic.Repo.Sqlite.Migrations.AddStopDetailToTurns do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "turns" ADD COLUMN "stop_detail" TEXT))
  def down, do: execute(~s(ALTER TABLE "turns" DROP COLUMN "stop_detail"))
end
