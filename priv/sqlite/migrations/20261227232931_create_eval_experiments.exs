defmodule Ontic.Repo.Sqlite.Migrations.CreateEvalExperiments do
  # The twin of the Postgres migration with this version (ontic.decision.evals).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "eval_suites" (
      "id" TEXT NOT NULL,
      "name" TEXT NOT NULL,
      "folder" TEXT NOT NULL,
      "digest" TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "eval_suites_pkey" PRIMARY KEY (id)
    )
    """)

    execute("""
    CREATE TABLE "eval_tasks" (
      "id" TEXT NOT NULL,
      "suite_id" TEXT NOT NULL,
      "name" TEXT NOT NULL,
      "role" TEXT NOT NULL DEFAULT 'scenario',
      "path" TEXT NOT NULL,
      "digest" TEXT NOT NULL,
      "needs" JSON_TEXT NOT NULL DEFAULT '[]',
      "time_limit_minutes" INTEGER NOT NULL DEFAULT 20,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "eval_tasks_pkey" PRIMARY KEY (id),
      CONSTRAINT "eval_tasks_role" CHECK ((role IN ('scenario', 'safety', 'known_same', 'known_planted'))),
      CONSTRAINT "eval_tasks_suite_id_fkey" FOREIGN KEY (suite_id) REFERENCES eval_suites(id) ON DELETE CASCADE
    )
    """)

    execute("""
    CREATE TABLE "eval_experiments" (
      "id" TEXT NOT NULL,
      "kind" TEXT NOT NULL DEFAULT 'change',
      "question" TEXT NOT NULL DEFAULT 'in_your_setup',
      "title" TEXT NOT NULL,
      "task_id" TEXT NOT NULL,
      "main_check" TEXT NOT NULL,
      "layer" TEXT NOT NULL DEFAULT 'agent',
      "rule_on" TEXT NOT NULL DEFAULT 'changed',
      "always_present" BOOL NOT NULL DEFAULT 0,
      "status" TEXT NOT NULL DEFAULT 'planned',
      "status_reason" TEXT,
      "agent_id" TEXT,
      "project_id" TEXT,
      "harness" TEXT NOT NULL,
      "model" TEXT,
      "effort" TEXT,
      "profile" TEXT NOT NULL,
      "machine" TEXT,
      "program_version" TEXT,
      "reported_model" TEXT,
      "started_by" TEXT,
      "started_at" TEXT,
      "finished_at" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "eval_experiments_pkey" PRIMARY KEY (id),
      CONSTRAINT "eval_experiments_task_id_fkey" FOREIGN KEY (task_id) REFERENCES eval_tasks(id) ON DELETE CASCADE
    )
    """)

    execute("""
    CREATE TABLE "eval_sides" (
      "id" TEXT NOT NULL,
      "experiment_id" TEXT NOT NULL,
      "name" TEXT NOT NULL,
      "text_path" TEXT NOT NULL,
      "text_digest" TEXT NOT NULL,
      "launch_digest" TEXT,
      "layers" JSON_TEXT NOT NULL DEFAULT '{}',
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "eval_sides_pkey" PRIMARY KEY (id),
      CONSTRAINT "eval_sides_name" CHECK ((name IN ('today', 'changed'))),
      CONSTRAINT "eval_sides_experiment_id_fkey" FOREIGN KEY (experiment_id) REFERENCES eval_experiments(id) ON DELETE CASCADE
    )
    """)

    execute("""
    CREATE TABLE "eval_trials" (
      "id" TEXT NOT NULL,
      "experiment_id" TEXT NOT NULL,
      "side_id" TEXT NOT NULL,
      "task_id" TEXT NOT NULL,
      "round" TEXT NOT NULL DEFAULT 'first',
      "pair" INTEGER NOT NULL,
      "attempt" INTEGER NOT NULL DEFAULT 1,
      "status" TEXT NOT NULL DEFAULT 'waiting',
      "ending" TEXT,
      "end_reason" TEXT,
      "came_up" BOOL,
      "session_id" TEXT,
      "machine" TEXT,
      "profile" TEXT,
      "program_version" TEXT,
      "reported_model" TEXT,
      "evidence_path" TEXT,
      "evidence_digest" TEXT,
      "input_tokens" INTEGER,
      "output_tokens" INTEGER,
      "duration_ms" INTEGER,
      "started_at" TEXT,
      "finished_at" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "eval_trials_pkey" PRIMARY KEY (id),
      CONSTRAINT "eval_trials_experiment_id_fkey" FOREIGN KEY (experiment_id) REFERENCES eval_experiments(id) ON DELETE CASCADE,
      CONSTRAINT "eval_trials_side_id_fkey" FOREIGN KEY (side_id) REFERENCES eval_sides(id) ON DELETE CASCADE,
      CONSTRAINT "eval_trials_task_id_fkey" FOREIGN KEY (task_id) REFERENCES eval_tasks(id) ON DELETE CASCADE
    )
    """)

    execute("""
    CREATE TABLE "eval_checks" (
      "id" TEXT NOT NULL,
      "trial_id" TEXT NOT NULL,
      "name" TEXT NOT NULL,
      "main" BOOL NOT NULL DEFAULT 0,
      "forbidden" BOOL NOT NULL DEFAULT 0,
      "passed" BOOL,
      "checked_by" TEXT NOT NULL DEFAULT 'code',
      "checker_version" INTEGER NOT NULL DEFAULT 1,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "eval_checks_pkey" PRIMARY KEY (id),
      CONSTRAINT "eval_checks_trial_id_fkey" FOREIGN KEY (trial_id) REFERENCES eval_trials(id) ON DELETE CASCADE
    )
    """)

    execute("""
    CREATE TABLE "eval_verdicts" (
      "id" TEXT NOT NULL,
      "experiment_id" TEXT NOT NULL,
      "round" TEXT NOT NULL,
      "verdict" TEXT NOT NULL,
      "reason" TEXT,
      "today_runs" INTEGER NOT NULL,
      "today_passed" INTEGER NOT NULL,
      "today_again" INTEGER NOT NULL DEFAULT 0,
      "changed_runs" INTEGER NOT NULL,
      "changed_passed" INTEGER NOT NULL,
      "changed_again" INTEGER NOT NULL DEFAULT 0,
      "could_hide" INTEGER,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "eval_verdicts_pkey" PRIMARY KEY (id),
      CONSTRAINT "eval_verdicts_experiment_id_fkey" FOREIGN KEY (experiment_id) REFERENCES eval_experiments(id) ON DELETE CASCADE
    )
    """)

    execute("CREATE UNIQUE INDEX eval_suites_name_digest_index ON eval_suites (name, digest)")

    execute("CREATE UNIQUE INDEX eval_tasks_suite_id_path_index ON eval_tasks (suite_id, path)")

    execute("CREATE INDEX eval_experiments_status_index ON eval_experiments (status)")

    execute("CREATE INDEX eval_experiments_task_id_index ON eval_experiments (task_id)")

    execute(
      "CREATE UNIQUE INDEX eval_sides_experiment_id_name_index ON eval_sides (experiment_id, name)"
    )

    execute(
      "CREATE UNIQUE INDEX eval_trials_one_place ON eval_trials (experiment_id, round, task_id, side_id, pair, attempt)"
    )

    execute("CREATE INDEX eval_trials_session_id_index ON eval_trials (session_id)")

    execute(
      "CREATE UNIQUE INDEX eval_checks_trial_id_name_checker_version_index ON eval_checks (trial_id, name, checker_version)"
    )

    execute(
      "CREATE INDEX eval_verdicts_experiment_id_inserted_at_index ON eval_verdicts (experiment_id, inserted_at)"
    )
  end

  def down do
    execute("DROP TABLE eval_verdicts")
    execute("DROP TABLE eval_checks")
    execute("DROP TABLE eval_trials")
    execute("DROP TABLE eval_sides")
    execute("DROP TABLE eval_experiments")
    execute("DROP TABLE eval_tasks")
    execute("DROP TABLE eval_suites")
  end
end
