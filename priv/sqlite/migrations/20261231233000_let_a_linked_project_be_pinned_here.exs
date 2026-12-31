defmodule Ontic.Repo.Sqlite.Migrations.LetALinkedProjectBePinnedHere do
  # The twin of the Postgres migration with this version (ontic.web.project.req.linked_pin).
  use Ecto.Migration

  def up,
    do:
      execute(
        ~s(ALTER TABLE "unpinned_linked_projects" ADD COLUMN "pinned" BOOL NOT NULL DEFAULT 0)
      )

  def down, do: execute(~s(ALTER TABLE "unpinned_linked_projects" DROP COLUMN "pinned"))
end
