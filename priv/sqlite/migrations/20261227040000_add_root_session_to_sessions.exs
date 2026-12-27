defmodule Ontic.Repo.Sqlite.Migrations.AddRootSessionToSessions do
  # The twin of the Postgres migration with this version (ontic.helpers.any_agent_asks).
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "sessions" ADD COLUMN "root_session_id" TEXT))
  def down, do: execute(~s(ALTER TABLE "sessions" DROP COLUMN "root_session_id"))
end
