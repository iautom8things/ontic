defmodule Ontic.Repo.Migrations.CreateWorkers do
  # Stage F (ontic.workers). One row per bw ticket a worker ran or waits to
  # run on: its project and board, the harness, model and profile the call
  # asked for, its place in the queue, its session ids, the track's stage,
  # the PR number and the own-ticket cleanup times. No column holds a tool
  # call's input, output or summary, or a message's text. It sits under the
  # ledger, so who started and who stopped a worker are changes with a name.
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def change do
    create table(:workers) do
      add :ticket_ref, :text, null: false
      add :title, :text
      add :project_id, references(:projects)
      add :board, :text, null: false
      add :repo, :text, null: false
      add :harness, :text
      add :model, :text
      add :profile, :text
      add :status, :text, null: false
      add :queued_at, :utc_datetime_usec
      add :started_by_agent_id, references(:agents)
      add :started_by_session_id, references(:sessions)
      add :started_at, :utc_datetime_usec
      add :session_id, references(:sessions)
      add :session_ids, {:array, :binary_id}, null: false, default: []
      add :worktree, :text
      add :stage, :text
      add :pr_number, :integer
      add :merged_at, :utc_datetime_usec
      add :stopped_at, :utc_datetime_usec
      add :stopped_by_agent_id, references(:agents)
      add :worktree_removed_at, :utc_datetime_usec
      add :branch_deleted_at, :utc_datetime_usec
      add :error, :text
      timestamps()
    end

    create unique_index(:workers, [:ticket_ref])
    create index(:workers, [:status, :queued_at])
    create index(:workers, [:session_id])

    create constraint(:workers, :workers_status,
             check: "status IN ('queued', 'starting', 'started', 'dequeued', 'failed')"
           )

    create constraint(:workers, :workers_stage,
             check:
               "stage IS NULL OR stage IN ('started', 'working', 'checks', 'pr_open', 'merged')"
           )

    create constraint(:workers, :workers_harness,
             check: "harness IS NULL OR harness IN ('claude', 'codex', 'antigravity', 'grok')"
           )

    LedgerMigration.audit_table(:workers)
  end
end
