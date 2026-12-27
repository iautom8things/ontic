defmodule Ontic.Repo.Sqlite.Migrations.CreateEvalJudgeExams do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "eval_judge_exams" (
      "id" TEXT NOT NULL,
      "harness" TEXT NOT NULL,
      "model" TEXT NOT NULL,
      "version" TEXT NOT NULL,
      "prompt" TEXT NOT NULL,
      "right" INTEGER NOT NULL,
      "missed" JSON_TEXT NOT NULL DEFAULT '[]',
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "eval_judge_exams_pkey" PRIMARY KEY (id),
      CONSTRAINT "eval_judge_exams_harness" CHECK ((harness IN ('claude', 'codex')))
    )
    """)

    execute(
      "CREATE INDEX eval_judge_exams_harness_model_prompt_inserted_at_index ON eval_judge_exams (harness, model, prompt, inserted_at)"
    )
  end

  def down, do: execute("DROP TABLE eval_judge_exams")
end
