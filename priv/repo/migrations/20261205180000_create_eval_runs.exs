defmodule Ontic.Repo.Migrations.CreateEvalRuns do
  # Stage V (ontic.evals). eval_runs holds one row per run of a question set
  # on a harness, eval_answers one row per answer with its citation lists and
  # grade, eval_rehearsal_questions the 3 agent-written rehearsal questions
  # kept apart from the owner's, and eval_slides a recorded Grok slide. Their
  # questions gain the sources they accepted and the answer they came from.
  #
  # No column holds answer text: the page reads it from harness storage by
  # session and turn (ontic.evals.citations_served_only).
  use Ecto.Migration

  import Ontic.Compat.LegacyOwner, only: [old: 1]

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def change do
    alter table(:eval_questions) do
      add :accepted_source_ids, {:array, :binary_id}, null: false, default: []
      add :accepted_answer_id, :binary_id
    end

    create table(:eval_rehearsal_questions) do
      add :project_id, references(:projects, type: :binary_id), null: false
      add :n, :integer, null: false
      add :text, :text, null: false
      add :board, :text, null: false
      add :ticket, :text, null: false
      add :accepted_source_ids, {:array, :binary_id}, null: false, default: []
      add :accepted_answer_id, :binary_id
      timestamps()
    end

    create unique_index(:eval_rehearsal_questions, [:project_id, :n])

    create constraint(:eval_rehearsal_questions, :eval_rehearsal_questions_n,
             check: "n BETWEEN 1 AND 3"
           )

    create table(:eval_runs) do
      add :project_id, references(:projects, type: :binary_id), null: false
      add :set, :text, null: false, default: "acceptance"
      add :harness, :text, null: false
      add :model, :text
      add :profile, :text, null: false
      add :session_id, :binary_id
      add :question_ids, {:array, :binary_id}, null: false, default: []
      add :status, :text, null: false, default: "running"
      add :asking, :integer
      add :failure_reason, :text
      add :reset_at, :utc_datetime_usec
      add :stopped_at, :integer
      add :started_at, :utc_datetime_usec, null: false
      add :finished_at, :utc_datetime_usec
      timestamps()
    end

    create index(:eval_runs, [:project_id, :set, :harness, :started_at])
    create index(:eval_runs, [:status])

    create unique_index(:eval_runs, [:project_id, :set, :harness],
             where: "status = 'running'",
             name: :eval_runs_one_running
           )

    create constraint(:eval_runs, :eval_runs_set, check: "set IN ('acceptance', 'rehearsal')")

    create constraint(:eval_runs, :eval_runs_harness,
             check: "harness IN ('claude', 'codex', 'antigravity', 'grok')"
           )

    create constraint(:eval_runs, :eval_runs_status,
             check: "status IN ('running', 'done', 'failed')"
           )

    create table(:eval_answers) do
      add :run_id, references(:eval_runs, type: :binary_id), null: false
      add :project_id, references(:projects, type: :binary_id), null: false
      add :question_id, :binary_id, null: false
      add :position, :integer, null: false
      add :session_id, :binary_id, null: false
      add :turn, :integer, null: false
      add :cited_refs, {:array, :text}, null: false, default: []
      add :cited_source_ids, {:array, :binary_id}, null: false, default: []
      add :unserved_refs, {:array, :text}, null: false, default: []
      add :unknown_refs, {:array, :text}, null: false, default: []
      add :grader_grade, :text
      add :missing_source_ids, {:array, :binary_id}, null: false, default: []
      add :grader_reason, :text
      add :grade, :text
      add :graded_by, :text
      timestamps()
    end

    create unique_index(:eval_answers, [:run_id, :position])
    create index(:eval_answers, [:question_id])

    create constraint(:eval_answers, :eval_answers_grade,
             check: "grade IS NULL OR grade IN ('right', 'wrong', 'pass', 'fail')"
           )

    create constraint(:eval_answers, :eval_answers_graded_by,
             check:
               "(grade IS NULL) = (graded_by IS NULL) AND (graded_by IS NULL OR graded_by IN ('#{old("owner")}', 'grader'))"
           )

    create constraint(:eval_answers, :eval_answers_grader_grade,
             check: "grader_grade IS NULL OR grader_grade IN ('pass', 'fail')"
           )

    create table(:eval_slides) do
      add :project_id, references(:projects, type: :binary_id), null: false
      add :harness, :text, null: false
      add :recorded_at, :utc_datetime_usec, null: false
      timestamps()
    end

    create unique_index(:eval_slides, [:project_id, :harness])
    create constraint(:eval_slides, :eval_slides_grok_only, check: "harness = 'grok'")

    LedgerMigration.audit_table(:eval_rehearsal_questions, exclude: [:text])

    Enum.each([:eval_runs, :eval_answers, :eval_slides], &LedgerMigration.audit_table/1)
  end
end
