defmodule Ontic.Repo.Sqlite.Migrations.AddShowsToSwarmPosts do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "swarm_posts" ADD COLUMN "shows" JSON_TEXT))
  def down, do: execute(~s(ALTER TABLE "swarm_posts" DROP COLUMN "shows"))
end
