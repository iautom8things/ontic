defmodule Ontic.Repo.Sqlite.Migrations.AddPermissionToWorkers do
  # The twin of the Postgres migration with this version (ontic.web.threads.req.permission_toggle).
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "workers" ADD COLUMN "permission" TEXT))
  def down, do: execute(~s(ALTER TABLE "workers" DROP COLUMN "permission"))
end
