defmodule Ontic.Repo.Sqlite.Migrations.LetEveryConversationHaveTerminals do
  # The twin of the Postgres migration with this version. SQLite cannot take back a NOT NULL, so the
  # table is built again. No other table refers to it.
  use Ecto.Migration

  @kept "id, thread_id, project_id, domain, backend, backend_ref, origin, access, " <>
          "tainted_after_auth, title, cwd, last_command, last_exit_code, closed_at, inserted_at"

  def up do
    build(
      ~s("thread_id" TEXT, "agent_id" TEXT, "ticket_ref" TEXT),
      """
      CONSTRAINT "terminals_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id) ON DELETE CASCADE,
      CONSTRAINT "terminals_one_conversation" CHECK ((((thread_id IS NOT NULL) + (agent_id IS NOT NULL) + (ticket_ref IS NOT NULL)) = 1)),
      """
    )

    execute("CREATE INDEX terminals_agent_id_index ON terminals (agent_id)")
    execute("CREATE INDEX terminals_ticket_ref_index ON terminals (ticket_ref)")
  end

  def down do
    execute("DELETE FROM terminals WHERE thread_id IS NULL")
    build(~s("thread_id" TEXT NOT NULL), "")
  end

  defp build(whose, checks) do
    execute("""
    CREATE TABLE "new_terminals" (
      "id" TEXT NOT NULL,
      #{whose},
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
      #{checks}
      CONSTRAINT "terminals_domain" CHECK ((domain IN ('work', 'personal'))),
      CONSTRAINT "terminals_origin" CHECK ((origin IN ('human', 'run_in_terminal', 'agent'))),
      CONSTRAINT "terminals_access" CHECK ((access IN ('private', 'read', 'type')))
    )
    """)

    execute("INSERT INTO new_terminals (#{@kept}) SELECT #{@kept} FROM terminals")
    execute("DROP TABLE terminals")
    execute("ALTER TABLE new_terminals RENAME TO terminals")
    execute("CREATE INDEX terminals_thread_id_index ON terminals (thread_id)")
    execute("CREATE INDEX terminals_project_id_index ON terminals (project_id)")
  end
end
