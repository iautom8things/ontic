defmodule Ontic.Repo.Sqlite.Migrations.CreateCommandRoutines do
  # The twin of the Postgres migration with this version (ontic.command_routines).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "command_routines" (
      "id" TEXT NOT NULL,
      "name" TEXT NOT NULL,
      "script" TEXT NOT NULL,
      "folder" TEXT NOT NULL,
      "environment" TEXT NOT NULL DEFAULT '',
      "cron" TEXT,
      "time_limit_minutes" INTEGER NOT NULL DEFAULT 240,
      "retries" INTEGER NOT NULL DEFAULT 0,
      "retry_minutes" INTEGER NOT NULL DEFAULT 5,
      "agent_id" TEXT,
      "instruction" TEXT,
      "delivery" TEXT NOT NULL DEFAULT 'own_thread',
      "thread_id" TEXT,
      "project_id" TEXT,
      "domain" TEXT NOT NULL,
      "enabled" BOOL NOT NULL DEFAULT 1,
      "paused_by" TEXT,
      "pause_note" TEXT,
      "next_run_at" TEXT,
      "last_success_at" TEXT,
      "failing_since" TEXT,
      "failed_runs" INTEGER NOT NULL DEFAULT 0,
      "missed_runs" INTEGER NOT NULL DEFAULT 0,
      "failure_told_at" TEXT,
      "failure_seen_at" TEXT,
      "told_digest" TEXT,
      "told_at" TEXT,
      "proposed_by_agent_id" TEXT,
      "deleted_at" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "command_routines_pkey" PRIMARY KEY (id),
      CONSTRAINT "command_routines_domain" CHECK ((domain IN ('work', 'personal'))),
      CONSTRAINT "command_routines_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id) ON DELETE SET NULL,
      CONSTRAINT "command_routines_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id) ON DELETE SET NULL,
      CONSTRAINT "command_routines_proposed_by_agent_id_fkey" FOREIGN KEY (proposed_by_agent_id) REFERENCES agents(id) ON DELETE SET NULL,
      CONSTRAINT "command_routines_thread_id_fkey" FOREIGN KEY (thread_id) REFERENCES threads(id) ON DELETE SET NULL
    )
    """)

    execute("""
    CREATE TABLE "command_runs" (
      "id" TEXT NOT NULL,
      "routine_id" TEXT,
      "trigger" TEXT NOT NULL,
      "asked_by_agent_id" TEXT,
      "asked_by_session_id" TEXT,
      "scheduled_for" TEXT,
      "name" TEXT NOT NULL,
      "script" TEXT NOT NULL,
      "folder" TEXT NOT NULL,
      "environment" TEXT NOT NULL DEFAULT '',
      "time_limit_minutes" INTEGER NOT NULL,
      "retries" INTEGER NOT NULL DEFAULT 0,
      "retry_minutes" INTEGER NOT NULL DEFAULT 5,
      "attempt" INTEGER NOT NULL DEFAULT 1,
      "pid" INTEGER,
      "group_id" INTEGER,
      "boot_id" TEXT,
      "started_at" TEXT,
      "retry_at" TEXT,
      "stop_requested_at" TEXT,
      "stopped_by" TEXT,
      "slots_passed" INTEGER NOT NULL DEFAULT 0,
      "restarts" INTEGER NOT NULL DEFAULT 0,
      "finished_at" TEXT,
      "outcome" TEXT,
      "exit_code" INTEGER,
      "reason" TEXT,
      "last_line" TEXT,
      "result" TEXT,
      "tell" TEXT,
      "tell_kind" TEXT,
      "tell_note" TEXT,
      "told_at" TEXT,
      "tell_thread_id" TEXT,
      "tell_error" TEXT,
      "seen_at" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "command_runs_pkey" PRIMARY KEY (id),
      CONSTRAINT "command_runs_routine_id_fkey" FOREIGN KEY (routine_id) REFERENCES command_routines(id) ON DELETE CASCADE
    )
    """)

    execute("CREATE INDEX command_routines_agent_id_index ON command_routines (agent_id)")

    execute("CREATE INDEX command_routines_deleted_at_index ON command_routines (deleted_at)")

    execute("CREATE INDEX command_routines_enabled_index ON command_routines (enabled)")

    execute(
      "CREATE UNIQUE INDEX command_runs_one_open ON command_runs (routine_id) WHERE (finished_at IS NULL)"
    )

    execute(
      "CREATE UNIQUE INDEX command_runs_one_per_slot ON command_runs (routine_id, scheduled_for) WHERE (trigger = 'scheduled')"
    )

    execute(
      "CREATE INDEX command_runs_routine_id_inserted_at_index ON command_runs (routine_id, inserted_at)"
    )

    execute("CREATE INDEX command_runs_tell_index ON command_runs (tell)")
  end

  def down do
    execute("DROP TABLE command_runs")
    execute("DROP TABLE command_routines")
  end
end
