defmodule Ontic.Repo.Sqlite.Migrations.AddPickedAtToThreads do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "threads" ADD COLUMN "picked_at" TEXT))

  def down, do: execute(~s(ALTER TABLE "threads" DROP COLUMN "picked_at"))
end
