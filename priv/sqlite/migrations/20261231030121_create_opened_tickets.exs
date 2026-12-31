defmodule Ontic.Repo.Sqlite.Migrations.CreateOpenedTickets do
  # The twin of the Postgres migration with this version (ontic.web.threads.req.thread_info).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "opened_tickets" (
      "id" TEXT NOT NULL,
      "session_id" TEXT NOT NULL,
      "ticket_id" TEXT NOT NULL CONSTRAINT opened_tickets_ticket_id_limit CHECK (length(ticket_id) <= 255),
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "opened_tickets_pkey" PRIMARY KEY (id),
      CONSTRAINT "opened_tickets_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE UNIQUE INDEX opened_tickets_session_id_ticket_id_index ON opened_tickets (session_id, ticket_id)"
    )
  end

  def down, do: execute("DROP TABLE opened_tickets")
end
