defmodule Ontic.Repo.Sqlite.Migrations.CreateOwnServerAllowances do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "own_server_allowances" (
      "id" TEXT NOT NULL,
      "kind" TEXT NOT NULL,
      "thing_id" TEXT NOT NULL,
      "server" TEXT NOT NULL,
      "digest" TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "own_server_allowances_pkey" PRIMARY KEY (id)
    )
    """)

    execute(
      "CREATE UNIQUE INDEX own_server_allowances_kind_thing_id_server_index ON own_server_allowances (kind, thing_id, server)"
    )
  end

  def down, do: execute("DROP TABLE own_server_allowances")
end
