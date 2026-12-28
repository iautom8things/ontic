defmodule Ontic.Repo.Sqlite.Migrations.LinkSwarms do
  # The twin of the Postgres migration with this version (ontic.swarms.linked).
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "swarms" ADD COLUMN "home" TEXT))
    execute(~s(ALTER TABLE "swarms" ADD COLUMN "waits_told" BOOL NOT NULL DEFAULT 0))
    execute(~s(ALTER TABLE "swarm_members" ADD COLUMN "peer" TEXT))
  end

  def down do
    execute(~s(ALTER TABLE "swarm_members" DROP COLUMN "peer"))
    execute(~s(ALTER TABLE "swarms" DROP COLUMN "waits_told"))
    execute(~s(ALTER TABLE "swarms" DROP COLUMN "home"))
  end
end
