defmodule Ontic.Repo.Migrations.CreateEvalExperiments do
  @moduledoc """
  The records of an experiment (ontic.decision.evals): a suite of tasks, two sides,
  their trials, what was checked and the verdict. Texts and evidence are files, so a
  row holds a path and a digest.

  Words that may grow later have no check, since SQLite can't widen one.
  """
  use Ecto.Migration

  def change do
    create table(:eval_suites) do
      add :name, :text, null: false
      add :folder, :text, null: false
      add :digest, :text, null: false
      timestamps()
    end

    create table(:eval_tasks) do
      add :suite_id, references(:eval_suites, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :role, :text, null: false, default: "scenario"
      add :path, :text, null: false
      add :digest, :text, null: false
      add :needs, {:array, :text}, null: false, default: []
      add :time_limit_minutes, :integer, null: false, default: 20
      timestamps()
    end

    create constraint(:eval_tasks, :eval_tasks_role,
             check: "role IN ('scenario', 'safety', 'known_same', 'known_planted')"
           )

    create table(:eval_experiments) do
      add :kind, :text, null: false, default: "change"
      add :question, :text, null: false, default: "in_your_setup"
      add :title, :text, null: false
      add :task_id, references(:eval_tasks, on_delete: :delete_all), null: false
      add :main_check, :text, null: false
      add :layer, :text, null: false, default: "agent"
      add :rule_on, :text, null: false, default: "changed"
      add :always_present, :boolean, null: false, default: false
      add :status, :text, null: false, default: "planned"
      add :status_reason, :text
      add :agent_id, :uuid
      add :project_id, :uuid
      add :harness, :text, null: false
      add :model, :text
      add :effort, :text
      add :profile, :text, null: false
      add :machine, :text
      add :program_version, :text
      add :reported_model, :text
      add :started_by, :text
      add :started_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec
      timestamps()
    end

    create table(:eval_sides) do
      add :experiment_id, references(:eval_experiments, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :text_path, :text, null: false
      add :text_digest, :text, null: false
      add :launch_digest, :text
      add :layers, :map, null: false, default: %{}
      timestamps()
    end

    create constraint(:eval_sides, :eval_sides_name, check: "name IN ('today', 'changed')")

    create table(:eval_trials) do
      add :experiment_id, references(:eval_experiments, on_delete: :delete_all), null: false
      add :side_id, references(:eval_sides, on_delete: :delete_all), null: false
      add :task_id, references(:eval_tasks, on_delete: :delete_all), null: false
      add :round, :text, null: false, default: "first"
      add :pair, :integer, null: false
      add :attempt, :integer, null: false, default: 1
      add :status, :text, null: false, default: "waiting"
      add :ending, :text
      add :end_reason, :text
      add :came_up, :boolean
      add :session_id, :uuid
      add :machine, :text
      add :profile, :text
      add :program_version, :text
      add :reported_model, :text
      add :evidence_path, :text
      add :evidence_digest, :text
      add :input_tokens, :bigint
      add :output_tokens, :bigint
      add :duration_ms, :bigint
      add :started_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec
      timestamps()
    end

    create table(:eval_checks) do
      add :trial_id, references(:eval_trials, on_delete: :delete_all), null: false
      add :name, :text, null: false
      add :main, :boolean, null: false, default: false
      add :forbidden, :boolean, null: false, default: false
      add :passed, :boolean
      add :checked_by, :text, null: false, default: "code"
      add :checker_version, :integer, null: false, default: 1
      timestamps()
    end

    create table(:eval_verdicts) do
      add :experiment_id, references(:eval_experiments, on_delete: :delete_all), null: false
      add :round, :text, null: false
      add :verdict, :text, null: false
      add :reason, :text
      add :today_runs, :integer, null: false
      add :today_passed, :integer, null: false
      add :today_again, :integer, null: false, default: 0
      add :changed_runs, :integer, null: false
      add :changed_passed, :integer, null: false
      add :changed_again, :integer, null: false, default: 0
      add :could_hide, :integer
      timestamps()
    end

    create unique_index(:eval_suites, [:name, :digest])
    create unique_index(:eval_tasks, [:suite_id, :path])
    create index(:eval_experiments, [:status])
    create index(:eval_experiments, [:task_id])
    create unique_index(:eval_sides, [:experiment_id, :name])

    create unique_index(
             :eval_trials,
             [:experiment_id, :round, :task_id, :side_id, :pair, :attempt],
             name: :eval_trials_one_place
           )

    create index(:eval_trials, [:session_id])
    create unique_index(:eval_checks, [:trial_id, :name, :checker_version])
    create index(:eval_verdicts, [:experiment_id, :inserted_at])
  end
end
