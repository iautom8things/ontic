defmodule Ontic.Repo.Sqlite.Migrations.KeepWhatLinkedMachinesSaid do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "fact_sync_said" (
      "fact_id" TEXT NOT NULL,
      "machine" TEXT NOT NULL,
      "review_rev" INTEGER,
      "review" JSON_TEXT,
      "life_rev" INTEGER,
      "life" JSON_TEXT,
      CONSTRAINT "fact_sync_said_pkey" PRIMARY KEY (fact_id),
      CONSTRAINT "fact_sync_said_fact_id_fkey" FOREIGN KEY (fact_id) REFERENCES facts(id)
    )
    """)
  end

  def down, do: execute(~s(DROP TABLE "fact_sync_said"))
end
