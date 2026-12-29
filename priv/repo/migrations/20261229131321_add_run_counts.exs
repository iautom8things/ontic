defmodule Ontic.Repo.Migrations.AddRunCounts do
  @moduledoc """
  How often a routine, a command and a PR watch ran. Ontic keeps
  only the newest runs, so the count starts from those that are left, and `runs_since` or
  `checks_since` says from when it counts. Nil means since the row was made.
  """
  use Ecto.Migration

  def up do
    for table <- [:schedules, :command_routines] do
      alter table(table) do
        add :runs_count, :integer, null: false, default: 0
        add :runs_since, :utc_datetime_usec
      end
    end

    alter table(:pr_watches) do
      add :checks_count, :integer, null: false, default: 0
      add :checks_since, :utc_datetime_usec
    end

    # A full list of runs may have lost older ones, so its oldest is where the count begins.
    execute("""
    UPDATE schedules SET runs_since =
      (SELECT r.inserted_at FROM schedule_runs r WHERE r.schedule_id = schedules.id
       ORDER BY r.inserted_at DESC LIMIT 1 OFFSET 19)
    """)

    execute("""
    UPDATE schedules SET runs_count =
      (SELECT count(*) FROM schedule_runs r WHERE r.schedule_id = schedules.id
       AND r.status = 'sent')
    """)

    execute("""
    UPDATE command_routines SET runs_since =
      (SELECT r.inserted_at FROM command_runs r WHERE r.routine_id = command_routines.id
       ORDER BY r.inserted_at DESC LIMIT 1 OFFSET 49)
    """)

    execute("""
    UPDATE command_routines SET runs_count =
      (SELECT count(*) FROM command_runs r WHERE r.routine_id = command_routines.id
       AND r.trigger <> 'test'
       AND (command_routines.runs_since IS NULL OR r.inserted_at >= command_routines.runs_since))
    """)

    # Of a PR watch only the time of its last check is stored.
    execute("""
    UPDATE pr_watches SET checks_count = 1, checks_since = last_checked_at
    WHERE last_checked_at IS NOT NULL
    """)
  end

  def down do
    for table <- [:schedules, :command_routines] do
      alter table(table) do
        remove :runs_count
        remove :runs_since
      end
    end

    alter table(:pr_watches) do
      remove :checks_count
      remove :checks_since
    end
  end
end
