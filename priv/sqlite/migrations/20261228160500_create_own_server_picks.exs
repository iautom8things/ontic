defmodule Ontic.Repo.Sqlite.Migrations.CreateOwnServerPicks do
  # The twin of the Postgres migration with this version. Its triggers are in
  # Ontic.Ledger.Triggers.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "own_server_picks" (
      "id" TEXT NOT NULL,
      "kind" TEXT NOT NULL,
      "thing_id" TEXT NOT NULL,
      "enabled" BOOL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "own_server_picks_pkey" PRIMARY KEY (id)
    )
    """)

    execute(
      "CREATE UNIQUE INDEX own_server_picks_kind_thing_id_index ON own_server_picks (kind, thing_id)"
    )
  end

  def down, do: execute("DROP TABLE own_server_picks")
end
