defmodule Ontic.Repo.Sqlite.Migrations.LetAnotherMachineKeepALogin do
  # The twin of the Postgres migration with this version (ontic.events.home).
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "home" TEXT NOT NULL DEFAULT ''))
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "given" BOOL NOT NULL DEFAULT 0))
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "reader" TEXT NOT NULL DEFAULT ''))

    execute("""
    CREATE TABLE "event_readers" (
      "id" TEXT NOT NULL,
      "source_id" TEXT NOT NULL,
      "machine" TEXT NOT NULL,
      "login" TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "event_readers_pkey" PRIMARY KEY (id),
      CONSTRAINT "event_readers_source_id_fkey" FOREIGN KEY (source_id) REFERENCES event_sources(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE UNIQUE INDEX event_readers_source_id_machine_index ON event_readers (source_id, machine)"
    )
  end

  def down do
    execute(~s(DROP TABLE "event_readers"))
    execute(~s(ALTER TABLE "event_sources" DROP COLUMN "reader"))
    execute(~s(ALTER TABLE "event_sources" DROP COLUMN "given"))
    execute(~s(ALTER TABLE "event_sources" DROP COLUMN "home"))
  end
end
