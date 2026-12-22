defmodule Ontic.Repo.Migrations.CreateSchedules do
  @moduledoc """
  The owner's routines (ontic.schedules): `schedules` holds each one's
  name, prompt, agent, five-field cron expression and where it delivers;
  `schedule_runs` holds its newest runs. Both are unaudited, like
  watches. The partial unique index on (schedule_id, scheduled_for) for
  scheduled runs is the guarantee that one slot runs once.
  """
  use Ecto.Migration

  def change do
    create table(:schedules) do
      add :name, :text, null: false
      add :prompt, :text, null: false
      add :agent_id, references(:agents, on_delete: :delete_all), null: false
      add :project_id, references(:projects, on_delete: :nilify_all)
      add :domain, :text, null: false
      add :cron, :text, null: false
      add :delivery, :text, null: false, default: "own_thread"
      add :enabled, :boolean, null: false, default: true
      add :next_run_at, :utc_datetime_usec
      add :thread_id, references(:threads, on_delete: :nilify_all)
      add :deleted_at, :utc_datetime_usec
      timestamps()
    end

    create constraint(:schedules, :schedules_domain, check: "domain IN ('work', 'personal')")

    create constraint(:schedules, :schedules_delivery,
             check: "delivery IN ('own_thread', 'main_chat')"
           )

    create index(:schedules, [:enabled])
    create index(:schedules, [:deleted_at])
    create index(:schedules, [:agent_id])
    create index(:schedules, [:domain])

    create table(:schedule_runs) do
      add :schedule_id, references(:schedules, on_delete: :delete_all), null: false
      add :trigger, :text, null: false
      add :scheduled_for, :utc_datetime_usec
      add :status, :text, null: false
      add :message_id, :text, null: false
      add :thread_id, :binary_id
      add :session_id, :binary_id
      add :error, :text
      add :started_at, :utc_datetime_usec, null: false
      add :finished_at, :utc_datetime_usec
      timestamps()
    end

    create constraint(:schedule_runs, :schedule_runs_trigger,
             check: "trigger IN ('scheduled', 'manual')"
           )

    create constraint(:schedule_runs, :schedule_runs_status,
             check: "status IN ('sent', 'failed', 'skipped')"
           )

    create unique_index(:schedule_runs, [:schedule_id, :scheduled_for],
             where: "trigger = 'scheduled'",
             name: :schedule_runs_one_per_slot
           )

    create unique_index(:schedule_runs, [:message_id])
    create index(:schedule_runs, [:schedule_id, "started_at DESC"])
  end
end
