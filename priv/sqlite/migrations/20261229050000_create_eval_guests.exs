defmodule Ontic.Repo.Sqlite.Migrations.CreateEvalGuests do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "eval_guests" (
      "id" TEXT NOT NULL,
      "peer" TEXT NOT NULL,
      "domain" TEXT NOT NULL,
      "experiment_id" TEXT NOT NULL,
      "state" TEXT NOT NULL,
      "session_id" TEXT,
      "result" JSON_TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "eval_guests_pkey" PRIMARY KEY (id),
      CONSTRAINT "eval_guests_domain" CHECK ((domain IN ('work', 'personal'))),
      CONSTRAINT "eval_guests_state" CHECK ((state IN ('accepted', 'running', 'ended', 'taken', 'stopped')))
    )
    """)
  end

  def down, do: execute("DROP TABLE eval_guests")
end
