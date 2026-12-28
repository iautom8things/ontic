defmodule Ontic.Repo.Sqlite.Migrations.AddSnoozedUntilToHolds do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "holds" ADD COLUMN "snoozed_until" TEXT))
  def down, do: execute(~s(ALTER TABLE "holds" DROP COLUMN "snoozed_until"))
end
