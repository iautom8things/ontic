defmodule Ontic.Repo.Sqlite.Migrations.CreateSentLayers do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "layer_texts" (
      "digest" TEXT NOT NULL,
      "text" TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "layer_texts_pkey" PRIMARY KEY (digest)
    )
    """)

    execute("""
    CREATE TABLE "sent_layers" (
      "id" TEXT NOT NULL,
      "session_id" TEXT NOT NULL,
      "turn" INTEGER NOT NULL,
      "position" INTEGER NOT NULL,
      "name" TEXT NOT NULL,
      "digest" TEXT NOT NULL,
      "bytes" INTEGER NOT NULL,
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "sent_layers_pkey" PRIMARY KEY (id),
      CONSTRAINT "sent_layers_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE UNIQUE INDEX sent_layers_session_id_turn_name_position_index ON sent_layers (session_id, turn, name, position)"
    )
  end

  def down do
    execute("DROP TABLE sent_layers")
    execute("DROP TABLE layer_texts")
  end
end
