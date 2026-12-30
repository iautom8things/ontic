defmodule Ontic.Repo.Sqlite.Migrations.LetFactsTravel do
  # The twin of the Postgres migration with this version (ontic.ontology.req.fact_sync).
  # Ontic.Ledger.Triggers makes the triggers, and reads fact_sync where Postgres has a setting.
  use Ecto.Migration

  def up do
    execute(~s|ALTER TABLE "facts" ADD COLUMN "life_rev" INTEGER NOT NULL DEFAULT 1|)
    execute(~s|ALTER TABLE "facts" ADD COLUMN "review_rev" INTEGER NOT NULL DEFAULT 1|)
    execute(~s|ALTER TABLE "facts" ADD COLUMN "written_by" TEXT|)
    execute(~s|ALTER TABLE "current_change" ADD COLUMN "fact_sync" TEXT|)

    execute("""
    CREATE TABLE "fact_sync_receipts" (
      "id" TEXT NOT NULL,
      "project_id" TEXT NOT NULL,
      "machine" TEXT NOT NULL,
      "change_id" TEXT NOT NULL,
      "fact_ids" JSON_TEXT NOT NULL,
      "changed" INTEGER NOT NULL,
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "fact_sync_receipts_pkey" PRIMARY KEY (id),
      CONSTRAINT "fact_sync_receipts_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
      CONSTRAINT "fact_sync_receipts_change_id_fkey" FOREIGN KEY (change_id) REFERENCES changes(id)
    )
    """)

    execute("CREATE INDEX fact_sync_receipts_project_id_index ON fact_sync_receipts (project_id)")

    execute("""
    CREATE TABLE "fact_sync_waiting" (
      "id" TEXT NOT NULL,
      "fact_id" TEXT NOT NULL,
      "link" TEXT NOT NULL,
      "target_id" TEXT NOT NULL,
      "life_rev" INTEGER,
      "settled_at" TEXT,
      "retired_at" TEXT,
      CONSTRAINT "fact_sync_waiting_pkey" PRIMARY KEY (id),
      CONSTRAINT "fact_sync_waiting_fact_id_fkey" FOREIGN KEY (fact_id) REFERENCES facts(id)
    )
    """)

    execute(
      "CREATE UNIQUE INDEX fact_sync_waiting_fact_id_link_target_id_index ON fact_sync_waiting (fact_id, link, target_id)"
    )

    execute("CREATE INDEX fact_sync_waiting_target_id_index ON fact_sync_waiting (target_id)")

    execute("""
    CREATE TABLE "fact_sync_refused" (
      "fact_id" TEXT NOT NULL,
      "machine" TEXT NOT NULL,
      "project_id" TEXT NOT NULL,
      "mark" TEXT NOT NULL,
      "here" TEXT,
      "reason" TEXT NOT NULL,
      "at" TEXT NOT NULL,
      CONSTRAINT "fact_sync_refused_pkey" PRIMARY KEY (fact_id, machine),
      CONSTRAINT "fact_sync_refused_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id)
    )
    """)

    execute("CREATE INDEX fact_sync_refused_project_id_index ON fact_sync_refused (project_id)")

    execute("""
    CREATE TABLE "fact_sync_held" (
      "fact_id" TEXT NOT NULL,
      "mark" TEXT NOT NULL,
      CONSTRAINT "fact_sync_held_pkey" PRIMARY KEY (fact_id),
      CONSTRAINT "fact_sync_held_fact_id_fkey" FOREIGN KEY (fact_id) REFERENCES facts(id)
    )
    """)
  end

  def down, do: :ok
end
