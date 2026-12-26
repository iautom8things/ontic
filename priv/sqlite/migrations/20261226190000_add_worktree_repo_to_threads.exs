defmodule Ontic.Repo.Sqlite.Migrations.AddWorktreeRepoToThreads do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute("ALTER TABLE threads ADD COLUMN worktree_repo TEXT")
  def down, do: execute("ALTER TABLE threads DROP COLUMN worktree_repo")
end
