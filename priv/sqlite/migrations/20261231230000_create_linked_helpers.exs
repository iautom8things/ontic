defmodule Ontic.Repo.Sqlite.Migrations.CreateLinkedHelpers do
  # The twin of the Postgres migration with this version (ontic.helpers.elsewhere).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "away_helpers" (
      "id" TEXT NOT NULL,
      "instance" TEXT NOT NULL CONSTRAINT away_helpers_instance_limit CHECK (length(instance) <= 255),
      "session_id" TEXT,
      "parent_session_id" TEXT NOT NULL,
      "domain" TEXT NOT NULL CONSTRAINT away_helpers_domain_limit CHECK (length(domain) <= 255),
      "status" TEXT NOT NULL CONSTRAINT away_helpers_status_limit CHECK (length(status) <= 255),
      "label" TEXT CONSTRAINT away_helpers_label_limit CHECK (length(label) <= 255),
      "title" TEXT CONSTRAINT away_helpers_title_limit CHECK (length(title) <= 255),
      "harness" TEXT CONSTRAINT away_helpers_harness_limit CHECK (length(harness) <= 255),
      "profile" TEXT CONSTRAINT away_helpers_profile_limit CHECK (length(profile) <= 255),
      "ended_at" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "away_helpers_pkey" PRIMARY KEY (id)
    )
    """)

    execute(
      "CREATE INDEX away_helpers_parent_session_id_index ON away_helpers (parent_session_id)"
    )

    execute("CREATE INDEX away_helpers_session_id_index ON away_helpers (session_id)")

    execute("""
    CREATE TABLE "guest_helpers" (
      "id" TEXT NOT NULL,
      "request" TEXT NOT NULL,
      "instance" TEXT NOT NULL CONSTRAINT guest_helpers_instance_limit CHECK (length(instance) <= 255),
      "domain" TEXT NOT NULL CONSTRAINT guest_helpers_domain_limit CHECK (length(domain) <= 255),
      "asker_session_id" TEXT NOT NULL,
      "asker" TEXT CONSTRAINT guest_helpers_asker_limit CHECK (length(asker) <= 255),
      "told_at" TEXT,
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "guest_helpers_pkey" PRIMARY KEY (id)
    )
    """)
  end

  def down do
    execute("DROP TABLE guest_helpers")
    execute("DROP TABLE away_helpers")
  end
end
