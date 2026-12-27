defmodule Ontic.Repo.Sqlite.Migrations.AddLeadThreadToProjects do
  # The twin of the Postgres migration with this version (ontic.agents.lead_chat).
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "projects" ADD COLUMN "lead_thread_id" TEXT))
  def down, do: execute(~s(ALTER TABLE "projects" DROP COLUMN "lead_thread_id"))
end
