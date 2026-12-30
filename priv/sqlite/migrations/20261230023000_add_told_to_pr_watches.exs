defmodule Ontic.Repo.Sqlite.Migrations.AddToldToPrWatches do
  # The twin of the Postgres migration with this version (ontic.workers.pr_watch).
  use Ecto.Migration

  def up, do: execute(~s(ALTER TABLE "pr_watches" ADD COLUMN "told" JSON_TEXT))
  def down, do: execute(~s(ALTER TABLE "pr_watches" DROP COLUMN "told"))
end
