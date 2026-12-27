defmodule Ontic.Repo.Migrations.CreateEvalJudgeExams do
  # Which model, version and prompt passed the known pairs (ontic.evals_judge.exam).
  use Ecto.Migration

  def change do
    create table(:eval_judge_exams) do
      add :harness, :text, null: false
      add :model, :text, null: false
      add :version, :text, null: false
      add :prompt, :text, null: false
      add :right, :integer, null: false
      add :missed, {:array, :text}, null: false, default: []
      timestamps(updated_at: false)
    end

    create index(:eval_judge_exams, [:harness, :model, :prompt, :inserted_at])

    create constraint(:eval_judge_exams, :eval_judge_exams_harness,
             check: "harness IN ('claude', 'codex')"
           )
  end
end
