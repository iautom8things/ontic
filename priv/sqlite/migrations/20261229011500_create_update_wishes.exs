defmodule Ontic.Repo.Sqlite.Migrations.CreateUpdateWishes do
  # The twin of the Postgres migration with this version. Its triggers are in
  # Ontic.Ledger.Triggers.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "update_wishes" (
      "id" TEXT NOT NULL,
      "version" TEXT NOT NULL,
      "changes" JSON_TEXT_LIST NOT NULL,
      "machines" JSON_TEXT NOT NULL,
      "asked_by" TEXT,
      "ended_at" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "update_wishes_pkey" PRIMARY KEY (id)
    )
    """)

    execute(
      "CREATE UNIQUE INDEX update_wishes_open_index ON update_wishes (((ended_at IS NULL))) WHERE (ended_at IS NULL)"
    )
  end

  def down, do: execute("DROP TABLE update_wishes")
end
