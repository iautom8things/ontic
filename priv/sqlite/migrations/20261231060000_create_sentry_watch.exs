defmodule Ontic.Repo.Sqlite.Migrations.CreateSentryWatch do
  # The twin of the Postgres migration with this version (ontic.sentry.rows).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "sentry_project_links" (
      "id" TEXT NOT NULL,
      "project_id" TEXT NOT NULL,
      "home_machine" TEXT NOT NULL,
      "home_gen" INTEGER NOT NULL,
      "source_id" TEXT NOT NULL,
      "tenant" TEXT NOT NULL,
      "sentry_project_id" TEXT NOT NULL,
      "sentry_project_slug" TEXT NOT NULL,
      "environment" TEXT NOT NULL,
      "status" TEXT NOT NULL,
      "board" TEXT NOT NULL,
      "claims_board" TEXT NOT NULL,
      "claims_remote" TEXT NOT NULL,
      "claim_ticket_id" TEXT NOT NULL,
      "claim_checked_at" TEXT,
      "wish_gen" INTEGER NOT NULL DEFAULT 1,
      "last_obs" INTEGER NOT NULL DEFAULT 0,
      "baseline_at" TEXT,
      "baseline_ids" JSON_TEXT_LIST NOT NULL DEFAULT '[]',
      "baseline_obs" INTEGER,
      "settings" JSON_TEXT NOT NULL DEFAULT '{}',
      "noise" JSON_TEXT_LIST NOT NULL DEFAULT '[]',
      "follows" JSON_TEXT_LIST NOT NULL DEFAULT '[]',
      "changes" JSON_TEXT_LIST NOT NULL DEFAULT '[]',
      "place" JSON_TEXT NOT NULL DEFAULT '{}',
      "facts" JSON_TEXT NOT NULL DEFAULT '{}',
      "facts_at" TEXT,
      "last_n" INTEGER NOT NULL DEFAULT 0,
      "last_state_at" TEXT,
      "gap_since" TEXT,
      "next_ask_at" TEXT,
      "urgent_ask_at" TEXT,
      "ended_at" TEXT,
      "end_reason" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "sentry_project_links_pkey" PRIMARY KEY (id),
      CONSTRAINT "sentry_project_links_project_id_fkey" FOREIGN KEY (project_id) REFERENCES projects(id),
      CONSTRAINT "sentry_project_links_source_id_fkey" FOREIGN KEY (source_id) REFERENCES event_sources(id)
    )
    """)

    execute("""
    CREATE TABLE "sentry_incidents" (
      "id" TEXT NOT NULL,
      "link_id" TEXT NOT NULL,
      "n" INTEGER NOT NULL,
      "sentry_issue_id" TEXT NOT NULL,
      "short_id" TEXT NOT NULL,
      "url" TEXT,
      "level" TEXT,
      "exception_type" TEXT,
      "file" TEXT,
      "state" TEXT NOT NULL,
      "reason" TEXT NOT NULL,
      "urgent" BOOL NOT NULL DEFAULT 0,
      "episode" INTEGER NOT NULL DEFAULT 1,
      "revision" INTEGER NOT NULL DEFAULT 0,
      "count" INTEGER NOT NULL,
      "users" INTEGER NOT NULL,
      "first_seen" TEXT NOT NULL,
      "last_seen" TEXT NOT NULL,
      "proof" JSON_TEXT,
      "snapshot" JSON_TEXT,
      "bad_proofs" INTEGER NOT NULL DEFAULT 0,
      "due_at" TEXT,
      "ask_id" TEXT,
      "asked_at" TEXT,
      "asked_count" INTEGER NOT NULL DEFAULT 0,
      "answer" JSON_TEXT,
      "snoozed_until" TEXT,
      "snooze_release" TEXT,
      "same_as_id" TEXT,
      "ticket_key" TEXT,
      "ticket_board" TEXT,
      "ticket_id" TEXT,
      "ticket_want" TEXT,
      "ticket_gen" INTEGER NOT NULL DEFAULT 0,
      "ticket_tried_at" TEXT,
      "ticket_error" TEXT,
      "start_id" TEXT,
      "worker_ref" TEXT,
      "pr_repo" TEXT,
      "pr_number" INTEGER,
      "merge_sha" TEXT,
      "merged_at" TEXT,
      "fix_release" TEXT,
      "deployed_at" TEXT,
      "deploy_proof" TEXT,
      "grace_until" TEXT,
      "quiet_from" TEXT,
      "watch_until" TEXT,
      "quiet_restarts" INTEGER NOT NULL DEFAULT 0,
      "reconciled_at" TEXT,
      "closed_at" TEXT,
      "closed_reason" TEXT,
      "noise" JSON_TEXT,
      "history" JSON_TEXT_LIST NOT NULL DEFAULT '[]',
      "log" JSON_TEXT_LIST NOT NULL DEFAULT '[]',
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "sentry_incidents_pkey" PRIMARY KEY (id),
      CONSTRAINT "sentry_incidents_link_id_fkey" FOREIGN KEY (link_id) REFERENCES sentry_project_links(id),
      CONSTRAINT "sentry_incidents_same_as_id_fkey" FOREIGN KEY (same_as_id) REFERENCES sentry_incidents(id)
    )
    """)

    execute("""
    CREATE TABLE "sentry_asks" (
      "id" TEXT NOT NULL,
      "link_id" TEXT NOT NULL,
      "code" TEXT NOT NULL,
      "home_machine" TEXT NOT NULL,
      "home_gen" INTEGER NOT NULL,
      "to_ref" JSON_TEXT NOT NULL DEFAULT '{}',
      "assign" JSON_TEXT NOT NULL DEFAULT '{}',
      "incidents" JSON_TEXT_LIST NOT NULL DEFAULT '[]',
      "sent_at" TEXT,
      "remind_at" TEXT,
      "ticket_at" TEXT,
      "consumed_at" TEXT,
      "void_at" TEXT,
      "void_reason" TEXT,
      "answer" JSON_TEXT,
      "outcome" JSON_TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "sentry_asks_pkey" PRIMARY KEY (id)
    )
    """)

    execute("""
    CREATE UNIQUE INDEX sentry_project_links_tenant_sentry_project_id_index ON sentry_project_links (tenant, sentry_project_id)
      WHERE (ended_at IS NULL)
    """)

    execute("""
    CREATE UNIQUE INDEX sentry_incidents_link_id_sentry_issue_id_index ON sentry_incidents (link_id, sentry_issue_id)
    """)

    execute("""
    CREATE UNIQUE INDEX sentry_incidents_link_id_n_index ON sentry_incidents (link_id, n)
    """)

    execute("""
    CREATE INDEX sentry_incidents_due_at_index ON sentry_incidents (due_at)
      WHERE (due_at IS NOT NULL)
    """)

    execute("""
    CREATE UNIQUE INDEX sentry_incidents_ticket_board_ticket_id_index ON sentry_incidents (ticket_board, ticket_id)
      WHERE (ticket_id IS NOT NULL)
    """)

    execute("""
    CREATE UNIQUE INDEX sentry_incidents_ticket_key_index ON sentry_incidents (ticket_key)
      WHERE (ticket_key IS NOT NULL)
    """)

    execute("""
    CREATE INDEX sentry_incidents_same_as_id_index ON sentry_incidents (same_as_id)
    """)

    execute("""
    CREATE UNIQUE INDEX sentry_asks_link_id_code_index ON sentry_asks (link_id, code)
    """)
  end

  def down do
    execute("DROP TABLE sentry_asks")
    execute("DROP TABLE sentry_incidents")
    execute("DROP TABLE sentry_project_links")
  end
end
