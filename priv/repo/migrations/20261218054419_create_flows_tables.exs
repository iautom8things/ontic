defmodule Ontic.Repo.Migrations.CreateFlowsTables do
  use Ecto.Migration

  def change do
    create table(:flow_runs, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :project_id, references(:projects, type: :binary_id, on_delete: :nilify_all)
      add :parent_thread_id, references(:threads, type: :binary_id, on_delete: :nilify_all)
      add :parent_session_id, references(:sessions, type: :binary_id, on_delete: :nilify_all)
      add :domain, :string
      add :title, :string, null: false
      add :mode, :string, null: false
      add :status, :string, null: false, default: "queued"
      add :definition, :map, null: false, default: %{}
      add :context, :map, null: false, default: %{}
      add :current_stage, :integer, null: false, default: 0
      add :error, :text
      add :started_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:flow_runs, :flow_runs_mode,
             check: "mode IN ('sequential', 'parallel', 'fan_out_join')"
           )

    create constraint(:flow_runs, :flow_runs_status,
             check: "status IN ('queued', 'running', 'completed', 'failed', 'cancelled')"
           )

    create constraint(:flow_runs, :flow_runs_domain,
             check: "domain IS NULL OR domain IN ('work', 'personal')"
           )

    create constraint(:flow_runs, :flow_runs_current_stage, check: "current_stage >= 0")

    create index(:flow_runs, [:status])
    create index(:flow_runs, [:parent_thread_id])
    create index(:flow_runs, [:project_id])
    create index(:flow_runs, [:inserted_at])

    create table(:flow_steps, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :flow_run_id, references(:flow_runs, type: :binary_id, on_delete: :delete_all),
        null: false

      add :stage_index, :integer, null: false
      add :name, :string, null: false
      add :role, :string
      add :prompt, :text, null: false
      add :harness, :string
      add :status, :string, null: false, default: "pending"
      add :session_id, :binary_id
      add :thread_id, :binary_id
      add :output, :text
      add :error, :text
      add :attempt, :integer, null: false, default: 0
      add :max_attempts, :integer, null: false, default: 2
      add :started_at, :utc_datetime_usec
      add :finished_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:flow_steps, :flow_steps_status,
             check: "status IN ('pending', 'running', 'completed', 'failed', 'cancelled')"
           )

    create constraint(:flow_steps, :flow_steps_stage_index, check: "stage_index >= 0")
    create constraint(:flow_steps, :flow_steps_attempt, check: "attempt >= 0")
    create constraint(:flow_steps, :flow_steps_max_attempts, check: "max_attempts >= 1")

    create index(:flow_steps, [:flow_run_id])
    create index(:flow_steps, [:flow_run_id, :stage_index])
    create index(:flow_steps, [:session_id])
    create index(:flow_steps, [:status])
  end
end
