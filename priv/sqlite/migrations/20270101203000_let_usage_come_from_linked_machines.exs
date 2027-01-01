defmodule Ontic.Repo.Sqlite.Migrations.LetUsageComeFromLinkedMachines do
  # The twin of the Postgres migration with this version (ontic.usage.linked).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "usage_machines" (
      "id" TEXT NOT NULL,
      "name" TEXT NOT NULL,
      "domains" JSON_TEXT NOT NULL,
      "entries_at" TEXT,
      "links_id" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "usage_machines_pkey" PRIMARY KEY (id)
    )
    """)

    execute("""
    CREATE TABLE "usage_sessions" (
      "id" TEXT NOT NULL,
      "machine" TEXT NOT NULL,
      "domain" TEXT,
      "kind" TEXT,
      "project_slug" TEXT,
      "project_name" TEXT,
      "repo_key" TEXT,
      "ticket_ref" TEXT,
      "parent_session_id" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "usage_sessions_pkey" PRIMARY KEY (id)
    )
    """)

    execute("CREATE INDEX usage_sessions_machine_index ON usage_sessions (machine)")

    execute("""
    CREATE TABLE "usage_linked_work" (
      "id" TEXT NOT NULL,
      "machine" TEXT NOT NULL,
      "session_id" TEXT NOT NULL,
      "repo_slug" TEXT NOT NULL,
      "pr_number" INTEGER NOT NULL,
      "event" TEXT NOT NULL,
      "title" TEXT,
      "at" TEXT NOT NULL,
      CONSTRAINT "usage_linked_work_pkey" PRIMARY KEY (id)
    )
    """)

    execute(
      "CREATE INDEX usage_linked_work_session_id_at_index ON usage_linked_work (session_id, at)"
    )

    execute(~s{ALTER TABLE "usage_entries" ADD COLUMN "machine" TEXT})
    execute(~s{ALTER TABLE "usage_entries" ADD COLUMN "linked_session_id" TEXT})

    execute("""
    CREATE INDEX usage_entries_linked_session_id_index ON usage_entries (linked_session_id)
    WHERE (linked_session_id IS NOT NULL)
    """)

    execute("CREATE INDEX usage_entries_updated_at_index ON usage_entries (updated_at)")
  end

  def down do
    execute("DELETE FROM usage_entries WHERE machine IS NOT NULL")
    execute("DROP INDEX usage_entries_updated_at_index")
    execute("DROP INDEX usage_entries_linked_session_id_index")
    execute(~s{ALTER TABLE "usage_entries" DROP COLUMN "linked_session_id"})
    execute(~s{ALTER TABLE "usage_entries" DROP COLUMN "machine"})
    execute("DROP TABLE usage_linked_work")
    execute("DROP TABLE usage_sessions")
    execute("DROP TABLE usage_machines")
  end
end
