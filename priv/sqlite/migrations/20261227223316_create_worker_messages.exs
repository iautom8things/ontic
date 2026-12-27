defmodule Ontic.Repo.Sqlite.Migrations.CreateWorkerMessages do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "worker_messages" (
      "id" TEXT NOT NULL,
      "ticket_ref" TEXT NOT NULL,
      "message_id" TEXT NOT NULL,
      "sender_session_id" TEXT NOT NULL,
      "sender_instance" TEXT,
      "sender_name" TEXT,
      "work_sender_name" TEXT,
      "via" TEXT NOT NULL,
      "text" TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "worker_messages_pkey" PRIMARY KEY (id)
    )
    """)

    execute(
      "CREATE UNIQUE INDEX worker_messages_ticket_ref_message_id_index ON worker_messages (ticket_ref, message_id)"
    )
  end

  def down, do: execute("DROP TABLE worker_messages")
end
