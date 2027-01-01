defmodule Ontic.Repo.Sqlite.Migrations.CreateTerminals do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "terminals" (
      "id" TEXT NOT NULL,
      "thread_id" TEXT NOT NULL,
      "project_id" TEXT,
      "domain" TEXT NOT NULL,
      "backend" TEXT NOT NULL,
      "backend_ref" JSON_TEXT NOT NULL,
      "origin" TEXT NOT NULL,
      "access" TEXT NOT NULL,
      "tainted_after_auth" BOOL NOT NULL DEFAULT 0,
      "title" TEXT,
      "cwd" TEXT,
      "last_command" TEXT,
      "last_exit_code" INTEGER,
      "closed_at" TEXT,
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "terminals_pkey" PRIMARY KEY (id),
      CONSTRAINT "terminals_thread_id_fkey" FOREIGN KEY (thread_id) REFERENCES threads(id) ON DELETE CASCADE,
      CONSTRAINT "terminals_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE SET NULL,
      CONSTRAINT "terminals_domain" CHECK ((domain IN ('work', 'personal'))),
      CONSTRAINT "terminals_origin" CHECK ((origin IN ('human', 'run_in_terminal', 'agent'))),
      CONSTRAINT "terminals_access" CHECK ((access IN ('private', 'read', 'type')))
    )
    """)

    execute("CREATE INDEX terminals_thread_id_index ON terminals (thread_id)")
    execute("CREATE INDEX terminals_project_id_index ON terminals (project_id)")
  end

  def down, do: execute("DROP TABLE terminals")
end
