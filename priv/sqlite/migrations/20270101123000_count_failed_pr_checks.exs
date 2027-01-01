defmodule Ontic.Repo.Sqlite.Migrations.CountFailedPrChecks do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute(~s{ALTER TABLE "pr_watches" ADD COLUMN "failed_checks" INTEGER NOT NULL DEFAULT 0})
  end

  def down do
    execute(~s{ALTER TABLE "pr_watches" DROP COLUMN "failed_checks"})
  end
end
