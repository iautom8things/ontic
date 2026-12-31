defmodule Ontic.Repo.Sqlite.Migrations.CountTheFailedReadsOfALogin do
  # The twin of the Postgres migration with this version (ontic.events.failing_login).
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "failed_reads" INTEGER NOT NULL DEFAULT 0))
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "failing_since" TEXT))
  end

  def down do
    execute(~s(ALTER TABLE "event_sources" DROP COLUMN "failing_since"))
    execute(~s(ALTER TABLE "event_sources" DROP COLUMN "failed_reads"))
  end
end
