defmodule Ontic.Repo.Migrations.CreateCommandRoutines do
  @moduledoc """
  Command routines (ontic.command_routines): `command_routines` holds each
  one's script, cadence and who hears about it, `command_runs` a copy of what
  each run ran and how it ended. Both are unaudited, like watches.

  command_runs_one_per_slot lets one slot run once and command_runs_one_open
  lets a routine have one run at a time. The words in trigger, outcome, tell and
  tell_kind have no check, since SQLite can't widen one later.
  """
  use Ecto.Migration

  def change do
    create table(:command_routines) do
      add :name, :text, null: false
      add :script, :text, null: false
      add :folder, :text, null: false
      add :environment, :text, null: false, default: ""
      add :cron, :text
      add :time_limit_minutes, :integer, null: false, default: 240
      add :retries, :integer, null: false, default: 0
      add :retry_minutes, :integer, null: false, default: 5
      add :agent_id, references(:agents, on_delete: :nilify_all)
      add :instruction, :text
      add :delivery, :text, null: false, default: "own_thread"
      add :thread_id, references(:threads, on_delete: :nilify_all)
      add :project_id, references(:projects, on_delete: :nilify_all)
      add :domain, :text, null: false
      add :enabled, :boolean, null: false, default: true
      add :paused_by, :text
      add :pause_note, :text
      add :next_run_at, :utc_datetime_usec
      add :last_success_at, :utc_datetime_usec
      add :failing_since, :utc_datetime_usec
      add :failed_runs, :integer, null: false, default: 0
      add :missed_runs, :integer, null: false, default: 0
      add :failure_told_at, :utc_datetime_usec
      add :failure_seen_at, :utc_datetime_usec
      add :told_digest, :text
      add :told_at, :utc_datetime_usec
      add :proposed_by_agent_id, references(:agents, on_delete: :nilify_all)
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    create constraint(:command_routines, :command_routines_domain,
             check: "domain IN ('work', 'personal')"
           )

    create index(:command_routines, [:enabled])
    create index(:command_routines, [:deleted_at])
    create index(:command_routines, [:agent_id])

    create table(:command_runs) do
      add :routine_id, references(:command_routines, on_delete: :delete_all)
      add :trigger, :text, null: false
      add :asked_by_agent_id, :binary_id
      add :asked_by_session_id, :binary_id
      add :scheduled_for, :utc_datetime_usec
      add :name, :text, null: false
      add :script, :text, null: false
      add :folder, :text, null: false
      add :environment, :text, null: false, default: ""
      add :time_limit_minutes, :integer, null: false
      add :retries, :integer, null: false, default: 0
      add :retry_minutes, :integer, null: false, default: 5
      add :attempt, :integer, null: false, default: 1
      add :pid, :integer
      add :group_id, :integer
      add :boot_id, :text
      add :started_at, :utc_datetime_usec
      add :retry_at, :utc_datetime_usec
      add :stop_requested_at, :utc_datetime_usec
      add :stopped_by, :text
      add :slots_passed, :integer, null: false, default: 0
      add :restarts, :integer, null: false, default: 0
      add :finished_at, :utc_datetime_usec
      add :outcome, :text
      add :exit_code, :integer
      add :reason, :text
      add :last_line, :text
      add :result, :text
      add :tell, :text
      add :tell_kind, :text
      add :tell_note, :text
      add :told_at, :utc_datetime_usec
      add :tell_thread_id, :binary_id
      add :tell_error, :text
      add :seen_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:command_runs, [:routine_id, :scheduled_for],
             where: "trigger = 'scheduled'",
             name: :command_runs_one_per_slot
           )

    create unique_index(:command_runs, [:routine_id],
             where: "finished_at IS NULL",
             name: :command_runs_one_open
           )

    create index(:command_runs, [:routine_id, :inserted_at])
    create index(:command_runs, [:tell])
  end
end
