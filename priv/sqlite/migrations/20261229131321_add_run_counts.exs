defmodule Ontic.Repo.Sqlite.Migrations.AddRunCounts do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  @columns [
    {"schedules", "runs"},
    {"command_routines", "runs"},
    {"pr_watches", "checks"}
  ]

  def up do
    for {table, what} <- @columns do
      execute(~s(ALTER TABLE "#{table}" ADD COLUMN "#{what}_count" INTEGER NOT NULL DEFAULT 0))
      execute(~s(ALTER TABLE "#{table}" ADD COLUMN "#{what}_since" TEXT))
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
    for {table, what} <- @columns do
      execute(~s(ALTER TABLE "#{table}" DROP COLUMN "#{what}_since"))
      execute(~s(ALTER TABLE "#{table}" DROP COLUMN "#{what}_count"))
    end
  end
end
