defmodule Ontic.Repo.Sqlite.Migrations.CreateEvalStandInCalls do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("ALTER TABLE sessions ADD COLUMN stand_ins JSON_TEXT")

    execute("""
    CREATE TABLE "eval_stand_in_calls" (
      "id" TEXT NOT NULL,
      "session_id" TEXT NOT NULL,
      "turn" INTEGER NOT NULL,
      "tool" TEXT NOT NULL,
      "arguments" JSON_TEXT NOT NULL DEFAULT '{}',
      "outcome" TEXT NOT NULL,
      "answer" JSON_TEXT NOT NULL DEFAULT '{}',
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "eval_stand_in_calls_pkey" PRIMARY KEY (id),
      CONSTRAINT "eval_stand_in_calls_outcome" CHECK ((outcome IN ('answered', 'refused', 'no_answer', 'not_held'))),
      CONSTRAINT "eval_stand_in_calls_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE INDEX eval_stand_in_calls_session_id_inserted_at_index ON eval_stand_in_calls (session_id, inserted_at)"
    )
  end

  def down do
    execute("DROP TABLE eval_stand_in_calls")
    execute("ALTER TABLE sessions DROP COLUMN stand_ins")
  end
end
