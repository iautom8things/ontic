defmodule Ontic.Repo.Sqlite.Migrations.AddLeadPinToProjects do
  # The twin of the Postgres migration with this version (ontic.agents.lead_pin).
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "projects" ADD COLUMN "lead_pin" JSON_TEXT))
  def down, do: execute(~s(ALTER TABLE "projects" DROP COLUMN "lead_pin"))
end
