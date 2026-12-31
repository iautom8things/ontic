defmodule Ontic.Repo.Sqlite.Migrations.LetEventsCarryStates do
  # The twin of the Postgres migration with this version (ontic.events.states).
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "obs" INTEGER NOT NULL DEFAULT 0))
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "principal_id" TEXT))
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "places" JSON_TEXT NOT NULL DEFAULT '{}'))
    execute(~s(ALTER TABLE "event_wishes" ADD COLUMN "home_gen" INTEGER))
    execute(~s(ALTER TABLE "event_wishes" ADD COLUMN "wish_gen" INTEGER))
  end

  def down do
    execute(~s(ALTER TABLE "event_wishes" DROP COLUMN "wish_gen"))
    execute(~s(ALTER TABLE "event_wishes" DROP COLUMN "home_gen"))
    execute(~s(ALTER TABLE "event_sources" DROP COLUMN "places"))
    execute(~s(ALTER TABLE "event_sources" DROP COLUMN "principal_id"))
    execute(~s(ALTER TABLE "event_sources" DROP COLUMN "obs"))
  end
end
