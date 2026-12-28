defmodule Ontic.Repo.Sqlite.Migrations.CreateEvalSweeps do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "eval_sweeps" (
      "id" TEXT NOT NULL,
      "agent_id" TEXT NOT NULL,
      "suite_id" TEXT NOT NULL,
      "schedule_id" TEXT,
      "parts" JSON_TEXT NOT NULL DEFAULT '[]',
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "eval_sweeps_pkey" PRIMARY KEY (id),
      CONSTRAINT "eval_sweeps_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id) ON DELETE CASCADE,
      CONSTRAINT "eval_sweeps_suite_id_fkey" FOREIGN KEY (suite_id) REFERENCES eval_suites(id) ON DELETE CASCADE,
      CONSTRAINT "eval_sweeps_schedule_id_fkey" FOREIGN KEY (schedule_id) REFERENCES schedules(id) ON DELETE SET NULL
    )
    """)

    execute("""
    CREATE TABLE "eval_sweep_changes" (
      "id" TEXT NOT NULL,
      "sweep_id" TEXT NOT NULL,
      "agent_id" TEXT NOT NULL,
      "part" TEXT NOT NULL,
      "text_digest" TEXT NOT NULL,
      "model" TEXT NOT NULL,
      "status" TEXT NOT NULL,
      "saved_version" INTEGER,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "eval_sweep_changes_pkey" PRIMARY KEY (id),
      CONSTRAINT "eval_sweep_changes_sweep_id_fkey" FOREIGN KEY (sweep_id) REFERENCES eval_sweeps(id) ON DELETE CASCADE,
      CONSTRAINT "eval_sweep_changes_agent_id_fkey" FOREIGN KEY (agent_id) REFERENCES agents(id) ON DELETE CASCADE,
      CONSTRAINT "eval_sweep_changes_status" CHECK ((status IN ('testing', 'waiting', 'saved', 'skipped', 'dropped')))
    )
    """)

    execute("""
    CREATE TABLE "eval_sweep_experiments" (
      "experiment_id" TEXT NOT NULL,
      "change_id" TEXT NOT NULL,
      CONSTRAINT "eval_sweep_experiments_pkey" PRIMARY KEY (experiment_id),
      CONSTRAINT "eval_sweep_experiments_experiment_id_fkey" FOREIGN KEY (experiment_id) REFERENCES eval_experiments(id) ON DELETE CASCADE,
      CONSTRAINT "eval_sweep_experiments_change_id_fkey" FOREIGN KEY (change_id) REFERENCES eval_sweep_changes(id) ON DELETE CASCADE
    )
    """)

    execute("CREATE UNIQUE INDEX eval_sweeps_schedule_id_index ON eval_sweeps (schedule_id)")
    execute("CREATE INDEX eval_sweeps_agent_id_index ON eval_sweeps (agent_id)")

    execute(
      "CREATE INDEX eval_sweep_changes_agent_id_part_index ON eval_sweep_changes (agent_id, part)"
    )

    execute(
      "CREATE UNIQUE INDEX eval_sweep_changes_one_open ON eval_sweep_changes (sweep_id) WHERE (status IN ('testing', 'waiting'))"
    )

    execute(
      "CREATE INDEX eval_sweep_experiments_change_id_index ON eval_sweep_experiments (change_id)"
    )
  end

  def down do
    execute("DROP TABLE eval_sweep_experiments")
    execute("DROP TABLE eval_sweep_changes")
    execute("DROP TABLE eval_sweeps")
  end
end
