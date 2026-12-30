defmodule Ontic.Repo.Sqlite.Migrations.AddPlanToolToSessions do
  # The twin of the Postgres migration with this version (ontic.runtime.session.req.plan_nudge).
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "sessions" ADD COLUMN "plan_tool" BOOL))
  def down, do: execute(~s(ALTER TABLE "sessions" DROP COLUMN "plan_tool"))
end
