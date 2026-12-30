defmodule Ontic.Repo.Sqlite.Migrations.CreateCardAsks do
  # The twin of the Postgres migration with this version (ontic.attention.card_asks).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "card_asks" (
      "id" TEXT NOT NULL,
      "card" TEXT NOT NULL,
      "n" INTEGER NOT NULL,
      "hold_id" TEXT,
      "domain" TEXT NOT NULL,
      "digest" TEXT,
      "question" TEXT NOT NULL,
      "reply" TEXT,
      "reads" JSON_TEXT NOT NULL DEFAULT '[]',
      "status" TEXT NOT NULL,
      "error" TEXT,
      "harness" TEXT NOT NULL,
      "profile" TEXT NOT NULL,
      "model" TEXT,
      "revision" INTEGER,
      "asked_by" TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "card_asks_pkey" PRIMARY KEY (id)
    )
    """)

    execute("CREATE UNIQUE INDEX card_asks_card_n_index ON card_asks (card, n)")

    execute(
      "CREATE UNIQUE INDEX card_asks_card_index ON card_asks (card) WHERE (status = 'thinking')"
    )

    execute("CREATE INDEX card_asks_inserted_at_index ON card_asks (inserted_at)")
  end

  def down, do: execute("DROP TABLE card_asks")
end
