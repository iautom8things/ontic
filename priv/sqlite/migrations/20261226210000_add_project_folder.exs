defmodule Ontic.Repo.Sqlite.Migrations.AddProjectFolder do
  # The twin of the Postgres migration with this version (ontic.web.project.req.project_form).
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "projects" ADD COLUMN "folder" TEXT))
  def down, do: execute(~s(ALTER TABLE "projects" DROP COLUMN "folder"))
end
