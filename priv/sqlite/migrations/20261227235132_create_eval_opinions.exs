defmodule Ontic.Repo.Sqlite.Migrations.CreateEvalOpinions do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "eval_opinions" (
      "id" TEXT NOT NULL,
      "a_trial_id" TEXT NOT NULL,
      "b_trial_id" TEXT NOT NULL,
      "harness" TEXT NOT NULL,
      "model" TEXT NOT NULL,
      "version" TEXT,
      "prompt" TEXT NOT NULL,
      "lean" TEXT,
      "why" TEXT,
      "silent" TEXT,
      "note" TEXT,
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "eval_opinions_pkey" PRIMARY KEY (id),
      CONSTRAINT "eval_opinions_a_trial_id_fkey" FOREIGN KEY (a_trial_id) REFERENCES eval_trials(id) ON DELETE CASCADE,
      CONSTRAINT "eval_opinions_b_trial_id_fkey" FOREIGN KEY (b_trial_id) REFERENCES eval_trials(id) ON DELETE CASCADE
    )
    """)

    execute("CREATE INDEX eval_opinions_a_trial_id_index ON eval_opinions (a_trial_id)")
    execute("CREATE INDEX eval_opinions_b_trial_id_index ON eval_opinions (b_trial_id)")
  end

  def down, do: execute("DROP TABLE eval_opinions")
end
