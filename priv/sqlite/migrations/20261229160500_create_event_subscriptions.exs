defmodule Ontic.Repo.Sqlite.Migrations.CreateEventSubscriptions do
  # The twin of the Postgres migration with this version (ontic.events).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "event_sources" (
      "id" TEXT NOT NULL,
      "provider" TEXT NOT NULL,
      "workspace" TEXT NOT NULL,
      "login" TEXT NOT NULL,
      "domain" TEXT NOT NULL,
      "cursor" JSON_TEXT NOT NULL,
      "version" INTEGER NOT NULL DEFAULT 0,
      "read_at" TEXT,
      "error" TEXT,
      "wait_until" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "event_sources_pkey" PRIMARY KEY (id),
      CONSTRAINT "event_sources_domain" CHECK ((domain IN ('work', 'personal')))
    )
    """)

    execute(
      "CREATE UNIQUE INDEX event_sources_provider_workspace_login_domain_index ON event_sources (provider, workspace, login, domain)"
    )

    execute("""
    CREATE TABLE "event_subscriptions" (
      "id" TEXT NOT NULL,
      "source_id" TEXT NOT NULL,
      "target_type" TEXT NOT NULL,
      "target_id" TEXT NOT NULL,
      "created_by_session_id" TEXT,
      "filter" JSON_TEXT NOT NULL,
      "status" TEXT NOT NULL DEFAULT 'starting',
      "end_reason" TEXT,
      "ended_at" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "event_subscriptions_pkey" PRIMARY KEY (id),
      CONSTRAINT "event_subscriptions_source_id_fkey" FOREIGN KEY (source_id) REFERENCES event_sources(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE INDEX event_subscriptions_source_id_status_index ON event_subscriptions (source_id, status)"
    )

    execute(
      "CREATE INDEX event_subscriptions_target_type_target_id_index ON event_subscriptions (target_type, target_id)"
    )

    execute("""
    CREATE TABLE "event_records" (
      "id" TEXT NOT NULL,
      "source_id" TEXT NOT NULL,
      "key" TEXT NOT NULL,
      "at" TEXT NOT NULL,
      "kind" TEXT,
      "resource" TEXT,
      "subject" TEXT,
      "actor" TEXT,
      "outside" BOOL,
      "text" TEXT,
      "url" TEXT,
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "event_records_pkey" PRIMARY KEY (id),
      CONSTRAINT "event_records_source_id_fkey" FOREIGN KEY (source_id) REFERENCES event_sources(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE UNIQUE INDEX event_records_source_id_key_index ON event_records (source_id, key)"
    )

    execute("CREATE INDEX event_records_inserted_at_index ON event_records (inserted_at)")

    execute("""
    CREATE TABLE "event_matches" (
      "id" TEXT NOT NULL,
      "subscription_id" TEXT NOT NULL,
      "record_id" TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "event_matches_pkey" PRIMARY KEY (id),
      CONSTRAINT "event_matches_subscription_id_fkey" FOREIGN KEY (subscription_id) REFERENCES event_subscriptions(id) ON DELETE CASCADE,
      CONSTRAINT "event_matches_record_id_fkey" FOREIGN KEY (record_id) REFERENCES event_records(id) ON DELETE CASCADE
    )
    """)

    execute(
      "CREATE UNIQUE INDEX event_matches_subscription_id_record_id_index ON event_matches (subscription_id, record_id)"
    )

    execute("CREATE INDEX event_matches_record_id_index ON event_matches (record_id)")
  end

  def down do
    execute("DROP TABLE event_matches")
    execute("DROP TABLE event_records")
    execute("DROP TABLE event_subscriptions")
    execute("DROP TABLE event_sources")
  end
end
