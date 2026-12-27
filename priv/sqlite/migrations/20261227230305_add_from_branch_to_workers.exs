defmodule Ontic.Repo.Sqlite.Migrations.AddFromBranchToWorkers do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up, do: execute("ALTER TABLE workers ADD COLUMN from_branch TEXT")
  def down, do: execute("ALTER TABLE workers DROP COLUMN from_branch")
end
