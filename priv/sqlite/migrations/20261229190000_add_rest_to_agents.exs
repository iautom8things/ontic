defmodule Ontic.Repo.Sqlite.Migrations.AddRestToAgents do
  # The twin of the Postgres migration with this version (ontic.agents.chief_rest).
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "agents" ADD COLUMN "rest" JSON_TEXT))
  def down, do: execute(~s(ALTER TABLE "agents" DROP COLUMN "rest"))
end
