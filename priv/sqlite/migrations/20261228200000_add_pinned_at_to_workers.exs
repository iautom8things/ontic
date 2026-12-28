defmodule Ontic.Repo.Sqlite.Migrations.AddPinnedAtToWorkers do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "workers" ADD COLUMN "pinned_at" TEXT))
  def down, do: execute(~s(ALTER TABLE "workers" DROP COLUMN "pinned_at"))
end
