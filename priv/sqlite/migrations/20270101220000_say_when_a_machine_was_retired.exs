defmodule Ontic.Repo.Sqlite.Migrations.SayWhenAMachineWasRetired do
  # The twin of the Postgres migration with this version (ontic.platform.copy_retire).
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "instances" ADD COLUMN "retired_at" TEXT))
  def down, do: execute(~s(ALTER TABLE "instances" DROP COLUMN "retired_at"))
end
