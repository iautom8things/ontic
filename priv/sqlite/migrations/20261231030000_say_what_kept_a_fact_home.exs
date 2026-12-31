defmodule Ontic.Repo.Sqlite.Migrations.SayWhatKeptAFactHome do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "fact_sync_held" ADD COLUMN "rule" TEXT))
  def down, do: execute(~s(ALTER TABLE "fact_sync_held" DROP COLUMN "rule"))
end
