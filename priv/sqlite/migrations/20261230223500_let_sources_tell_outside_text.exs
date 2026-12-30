defmodule Ontic.Repo.Sqlite.Migrations.LetSourcesTellOutsideText do
  # The twin of the Postgres migration with this version (ontic.events.outside_text).
  use Ecto.Migration

  def up,
    do: execute(~s(ALTER TABLE "event_sources" ADD COLUMN "outside_text" BOOL NOT NULL DEFAULT 0))

  def down, do: execute(~s(ALTER TABLE "event_sources" DROP COLUMN "outside_text"))
end
