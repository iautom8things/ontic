defmodule Ontic.Repo.Sqlite.Migrations.CreateEvalFolders do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "eval_folders" (
      "id" TEXT NOT NULL,
      "path" TEXT NOT NULL,
      "domain" TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "eval_folders_pkey" PRIMARY KEY (id)
    )
    """)

    execute("CREATE UNIQUE INDEX eval_folders_path_domain_index ON eval_folders (path, domain)")
  end

  def down, do: execute("DROP TABLE eval_folders")
end
