defmodule Ontic.Repo.Sqlite.Migrations.CreateDraftRevisions do
  # The twin of the Postgres migration with this version. Its triggers are in
  # Ontic.Ledger.Triggers.
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "holds" ADD COLUMN "revision" INTEGER NOT NULL DEFAULT 0))

    execute("""
    CREATE TABLE "draft_revisions" (
      "id" TEXT NOT NULL,
      "hold_id" TEXT NOT NULL,
      "n" INTEGER NOT NULL,
      "by" TEXT NOT NULL,
      "actor" TEXT,
      "fields" JSON_TEXT NOT NULL,
      "screen" JSON_TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "draft_revisions_pkey" PRIMARY KEY (id),
      CONSTRAINT "draft_revisions_by" CHECK (("by" IN ('agent', 'owner', 'card'))),
      CONSTRAINT "draft_revisions_hold_id_fkey" FOREIGN KEY (hold_id) REFERENCES holds(id)
    )
    """)

    execute("CREATE UNIQUE INDEX draft_revisions_hold_id_n_index ON draft_revisions (hold_id, n)")
  end

  def down do
    execute("DROP TABLE draft_revisions")
    execute(~s(ALTER TABLE "holds" DROP COLUMN "revision"))
  end
end
