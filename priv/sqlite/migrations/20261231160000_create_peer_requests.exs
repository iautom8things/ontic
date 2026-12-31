defmodule Ontic.Repo.Sqlite.Migrations.CreatePeerRequests do
  # The twin of the Postgres migration with this version (ontic.tools.acts_elsewhere).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "peer_requests" (
      "id" TEXT NOT NULL,
      "instance" TEXT NOT NULL CONSTRAINT peer_requests_instance_limit CHECK (length(instance) <= 255),
      "request" TEXT NOT NULL CONSTRAINT peer_requests_request_limit CHECK (length(request) <= 255),
      "answer" JSON_TEXT,
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "peer_requests_pkey" PRIMARY KEY (id)
    )
    """)

    execute(
      "CREATE UNIQUE INDEX peer_requests_instance_request_index ON peer_requests (instance, request)"
    )

    execute("CREATE INDEX peer_requests_inserted_at_index ON peer_requests (inserted_at)")
  end

  def down, do: execute("DROP TABLE peer_requests")
end
