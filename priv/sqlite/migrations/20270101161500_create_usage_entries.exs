defmodule Ontic.Repo.Sqlite.Migrations.CreateUsageEntries do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "usage_entries" (
      "id" TEXT NOT NULL,
      "bucket_at" TEXT NOT NULL,
      "session_id" TEXT,
      "harness" TEXT NOT NULL,
      "source_session_id" TEXT,
      "profile" TEXT,
      "domain" TEXT,
      "account_key" TEXT,
      "model" TEXT,
      "tier" TEXT,
      "band" TEXT,
      "assumed" BOOL NOT NULL DEFAULT 0,
      "filled" BOOL NOT NULL DEFAULT 0,
      "turns" INTEGER NOT NULL DEFAULT 0,
      "input" INTEGER NOT NULL DEFAULT 0,
      "output" INTEGER NOT NULL DEFAULT 0,
      "cache_read" INTEGER NOT NULL DEFAULT 0,
      "cache_write" INTEGER NOT NULL DEFAULT 0,
      "cache_write_5m" INTEGER NOT NULL DEFAULT 0,
      "cache_write_1h" INTEGER NOT NULL DEFAULT 0,
      "thinking" INTEGER NOT NULL DEFAULT 0,
      "reported_usd" REAL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "usage_entries_pkey" PRIMARY KEY (id),
      CONSTRAINT "usage_entries_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id) ON DELETE SET NULL
    )
    """)

    execute(
      "CREATE INDEX usage_entries_session_id_bucket_at_index ON usage_entries (session_id, bucket_at)"
    )

    execute("CREATE INDEX usage_entries_bucket_at_index ON usage_entries (bucket_at)")
    execute(~s{ALTER TABLE "turns" ADD COLUMN "usage_counted" TEXT})

    execute("""
    CREATE INDEX turns_not_counted_index ON turns (ended_at)
    WHERE (usage_counted IS NULL)
    """)
  end

  def down do
    execute("DROP INDEX turns_not_counted_index")
    execute(~s{ALTER TABLE "turns" DROP COLUMN "usage_counted"})
    execute(~s{DROP TABLE "usage_entries"})
  end
end
