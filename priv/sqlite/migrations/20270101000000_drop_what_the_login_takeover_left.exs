defmodule Ontic.Repo.Sqlite.Migrations.DropWhatTheLoginTakeoverLeft do
  # The twin of the Postgres migration with this version (ontic.events.own_login).
  use Ecto.Migration

  # Persisted, so the compiler keeps it without a reader.
  Module.register_attribute(__MODULE__, :delayed_drop, persist: true)
  @delayed_drop "0.2.1238"

  def up do
    execute(~s(DROP TABLE "event_moves"))
    execute(~s(DROP TABLE "event_readers"))

    for column <- ~w(home given reader preferred asked_at),
        do: execute(~s(ALTER TABLE "event_sources" DROP COLUMN "#{column}"))
  end

  # They come back empty.
  def down do
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "home" TEXT NOT NULL DEFAULT ''))
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "given" BOOL NOT NULL DEFAULT 0))
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "reader" TEXT NOT NULL DEFAULT ''))
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "preferred" TEXT NOT NULL DEFAULT ''))
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "asked_at" TEXT))

    execute("""
    CREATE TABLE "event_readers" (
      "id" TEXT NOT NULL,
      "source_id" TEXT NOT NULL,
      "machine" TEXT NOT NULL,
      "login" TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      "missed" INTEGER NOT NULL DEFAULT 0,
      "steady_since" TEXT,
      "error" TEXT,
      "signed_out" BOOL NOT NULL DEFAULT 0,
      CONSTRAINT "event_readers_pkey" PRIMARY KEY (id),
      CONSTRAINT "event_readers_source_id_fkey" FOREIGN KEY (source_id) REFERENCES event_sources(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE UNIQUE INDEX event_readers_source_id_machine_index ON event_readers (source_id, machine)"
    )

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
end
