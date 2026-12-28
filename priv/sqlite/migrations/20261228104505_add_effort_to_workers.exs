defmodule Ontic.Repo.Sqlite.Migrations.AddEffortToWorkers do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "workers" ADD COLUMN "effort" TEXT))
  def down, do: execute(~s(ALTER TABLE "workers" DROP COLUMN "effort"))
end
