defmodule Ontic.Repo.Sqlite.Migrations.AddConnectedToEventSources do
  # The twin of the Postgres migration with this version (ontic.events.connect).
  use Ecto.Migration

  def up,
    do: execute(~s(ALTER TABLE "event_sources" ADD COLUMN "connected" BOOL NOT NULL DEFAULT 0))

  def down, do: execute(~s(ALTER TABLE "event_sources" DROP COLUMN "connected"))
end
