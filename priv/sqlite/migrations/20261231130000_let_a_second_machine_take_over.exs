defmodule Ontic.Repo.Sqlite.Migrations.LetASecondMachineTakeOver do
  # The twin of the Postgres migration with this version (ontic.events.lead).
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "preferred" TEXT NOT NULL DEFAULT ''))
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "asked_at" TEXT))
    execute(~s(ALTER TABLE "event_readers" ADD COLUMN "missed" INTEGER NOT NULL DEFAULT 0))
    execute(~s(ALTER TABLE "event_readers" ADD COLUMN "steady_since" TEXT))
    execute(~s(ALTER TABLE "event_readers" ADD COLUMN "error" TEXT))
    execute(~s(ALTER TABLE "event_readers" ADD COLUMN "signed_out" BOOL NOT NULL DEFAULT 0))

    execute("""
    CREATE TABLE "event_moves" (
      "id" TEXT NOT NULL,
      "source_id" TEXT NOT NULL,
      "from" TEXT,
      "to" TEXT,
      "reason" TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "event_moves_pkey" PRIMARY KEY (id),
      CONSTRAINT "event_moves_source_id_fkey" FOREIGN KEY (source_id) REFERENCES event_sources(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE INDEX event_moves_source_id_inserted_at_index ON event_moves (source_id, inserted_at)"
    )
  end

  def down do
    execute(~s(DROP TABLE "event_moves"))

    for column <- ~w(signed_out error steady_since missed),
        do: execute(~s(ALTER TABLE "event_readers" DROP COLUMN "#{column}"))

    execute(~s(ALTER TABLE "event_sources" DROP COLUMN "asked_at"))
    execute(~s(ALTER TABLE "event_sources" DROP COLUMN "preferred"))
  end
end
