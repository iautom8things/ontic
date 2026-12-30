defmodule Ontic.Repo.Sqlite.Migrations.LetSourcesIncludeDirectMessages do
  # The twin of the Postgres migration with this version (ontic.events.slack_direct).
  use Ecto.Migration

  def up,
    do:
      execute(~s(ALTER TABLE "event_sources" ADD COLUMN "include_direct" BOOL NOT NULL DEFAULT 0))

  def down, do: execute(~s(ALTER TABLE "event_sources" DROP COLUMN "include_direct"))
end
