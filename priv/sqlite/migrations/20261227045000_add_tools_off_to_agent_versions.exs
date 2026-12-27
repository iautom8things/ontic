defmodule Ontic.Repo.Sqlite.Migrations.AddToolsOffToAgentVersions do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "agent_versions" ADD COLUMN "tools_off" JSON_TEXT))
  def down, do: execute(~s(ALTER TABLE "agent_versions" DROP COLUMN "tools_off"))
end
