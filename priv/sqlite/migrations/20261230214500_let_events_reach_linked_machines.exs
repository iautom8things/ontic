defmodule Ontic.Repo.Sqlite.Migrations.LetEventsReachLinkedMachines do
  # The twin of the Postgres migration with this version (ontic.events.linked).
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "event_sources" ADD COLUMN "machine" TEXT NOT NULL DEFAULT ''))
    execute(~s(ALTER TABLE "event_subscriptions" ADD COLUMN "wish_id" TEXT))

    execute("""
    CREATE TABLE "event_wishes" (
      "id" TEXT NOT NULL,
      "source_id" TEXT NOT NULL,
      "machine" TEXT NOT NULL,
      "wish" TEXT NOT NULL,
      "filter" JSON_TEXT NOT NULL,
      "text" BOOL NOT NULL DEFAULT 0,
      "status" TEXT NOT NULL DEFAULT 'starting',
      "asked_at" TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "event_wishes_pkey" PRIMARY KEY (id),
      CONSTRAINT "event_wishes_source_id_fkey" FOREIGN KEY (source_id) REFERENCES event_sources(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE UNIQUE INDEX event_wishes_source_id_machine_wish_index ON event_wishes (source_id, machine, wish)"
    )

    execute("""
    CREATE TABLE "peer_event_outbox" (
      "id" TEXT NOT NULL,
      "source_id" TEXT NOT NULL,
      "machine" TEXT NOT NULL,
      "event" JSON_TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "peer_event_outbox_pkey" PRIMARY KEY (id),
      CONSTRAINT "peer_event_outbox_source_id_fkey" FOREIGN KEY (source_id) REFERENCES event_sources(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE INDEX peer_event_outbox_source_id_machine_index ON peer_event_outbox (source_id, machine)"
    )
  end

  def down do
    execute(~s(DROP TABLE "peer_event_outbox"))
    execute(~s(DROP TABLE "event_wishes"))
    execute(~s(ALTER TABLE "event_subscriptions" DROP COLUMN "wish_id"))
    execute(~s(ALTER TABLE "event_sources" DROP COLUMN "machine"))
  end
end
