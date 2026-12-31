defmodule Ontic.Repo.Sqlite.Migrations.LetEventsSayWhatWasNotTold do
  # The twin of the Postgres migration with this version (ontic.events.echoes, ontic.events.gap).
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "event_subscriptions" ADD COLUMN "echoes" INTEGER NOT NULL DEFAULT 0))

    execute(~s(ALTER TABLE "event_wishes" ADD COLUMN "echoes" INTEGER NOT NULL DEFAULT 0))
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "gap_since" TEXT))
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "gap_until" TEXT))
  end

  def down do
    execute(~s(ALTER TABLE "event_sources" DROP COLUMN "gap_until"))
    execute(~s(ALTER TABLE "event_sources" DROP COLUMN "gap_since"))
    execute(~s(ALTER TABLE "event_wishes" DROP COLUMN "echoes"))
    execute(~s(ALTER TABLE "event_subscriptions" DROP COLUMN "echoes"))
  end
end
