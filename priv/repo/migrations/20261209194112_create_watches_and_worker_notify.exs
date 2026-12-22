defmodule Ontic.Repo.Migrations.CreateWatchesAndWorkerNotify do
  # W1 (ontic.tools.watches, ontic.workers.notify_starter). A watch wakes the
  # session that set it, later or on an interval, through an Oban job, so no
  # harness schedule keeps an idle process alive. Watches are unaudited, like
  # sessions: the table holds a label, a stop condition and timing, never a
  # prompt. Every bound the tool enforces is also a CHECK here.
  # workers.notify_starter says whether the worker's end or failed start goes
  # back to the session that started it; existing workers keep false.
  # Reversible: rolling back drops the table and the column.
  use Ecto.Migration

  import Ontic.Compat.LegacyOwner, only: [old: 1]

  def change do
    create table(:watches) do
      add :project_id, references(:projects, on_delete: :nilify_all)
      add :domain, :text, null: false
      add :kind, :text, null: false
      add :status, :text, null: false, default: "active"
      add :target_type, :text, null: false
      add :target_id, :text, null: false
      add :created_by_agent_id, references(:agents, on_delete: :nilify_all)
      add :created_by_session_id, :binary_id
      add :dedupe_key, :text
      add :max_runs, :integer, null: false
      add :runs_count, :integer, null: false, default: 0
      add :interval_seconds, :integer
      add :backoff, :text, null: false, default: "none"
      add :max_interval_seconds, :integer, null: false, default: 3600
      add :expires_at, :utc_datetime_usec, null: false
      add :next_run_at, :utc_datetime_usec, null: false
      add :last_run_at, :utc_datetime_usec
      add :ended_at, :utc_datetime_usec
      add :end_reason, :text
      add :consecutive_errors, :integer, null: false, default: 0
      add :label, :text, null: false
      add :stop_condition, :text
      timestamps()
    end

    create constraint(:watches, :watches_domain, check: "domain IN ('work', 'personal')")
    create constraint(:watches, :watches_kind, check: "kind IN ('timer', 'interval')")

    create constraint(:watches, :watches_status,
             check: "status IN ('active', 'done', 'cancelled', 'expired', 'failed')"
           )

    create constraint(:watches, :watches_target_type,
             check: "target_type IN ('agent', 'worker', 'thread')"
           )

    create constraint(:watches, :watches_max_runs, check: "max_runs BETWEEN 1 AND 50")
    create constraint(:watches, :watches_runs_count, check: "runs_count BETWEEN 0 AND max_runs")

    create constraint(:watches, :watches_interval_seconds,
             check:
               "(kind <> 'interval' AND interval_seconds IS NULL) OR " <>
                 "(kind = 'interval' AND interval_seconds IS NOT NULL AND interval_seconds >= 60)"
           )

    create constraint(:watches, :watches_backoff, check: "backoff IN ('none', '1.5x', '2x')")

    create constraint(:watches, :watches_max_interval_seconds,
             check: "max_interval_seconds BETWEEN 60 AND 3600"
           )

    create constraint(:watches, :watches_end_reason,
             check:
               "end_reason IN ('max_runs', 'expired', 'cancelled', 'replaced', '#{old("ended_by_owner")}', " <>
                 "'worker_stopped', 'worker_merged', 'worktree_removed', 'thread_archived', 'errors')"
           )

    create constraint(:watches, :watches_consecutive_errors,
             check: "consecutive_errors BETWEEN 0 AND 3"
           )

    create constraint(:watches, :watches_label_length,
             check: "char_length(label) BETWEEN 1 AND 120"
           )

    create constraint(:watches, :watches_stop_condition_length,
             check: "char_length(stop_condition) <= 500"
           )

    create constraint(:watches, :watches_dedupe_key_length,
             check: "char_length(dedupe_key) <= 120"
           )

    create unique_index(:watches, [:target_type, :target_id, :dedupe_key],
             name: :watches_active_dedupe_index,
             where: "status = 'active' AND dedupe_key IS NOT NULL"
           )

    create index(:watches, [:target_type, :target_id],
             name: :watches_active_target_index,
             where: "status = 'active'"
           )

    alter table(:workers) do
      add :notify_starter, :boolean, null: false, default: false
    end
  end
end
