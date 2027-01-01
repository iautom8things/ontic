defmodule Ontic.Repo.Sqlite.Migrations.CreateUsageWorkLinks do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "usage_work_links" (
      "id" TEXT NOT NULL,
      "session_id" TEXT,
      "repo_slug" TEXT NOT NULL,
      "pr_number" INTEGER NOT NULL,
      "event" TEXT NOT NULL,
      "title" TEXT,
      "at" TEXT NOT NULL,
      CONSTRAINT "usage_work_links_pkey" PRIMARY KEY (id),
      CONSTRAINT "usage_work_links_session_id_fkey" FOREIGN KEY (session_id) REFERENCES sessions(id) ON DELETE SET NULL
    )
    """)

    execute("""
    CREATE UNIQUE INDEX usage_work_links_once_index ON usage_work_links (repo_slug, pr_number, event)
    WHERE (event <> 'touched')
    """)

    execute(
      "CREATE INDEX usage_work_links_session_id_at_index ON usage_work_links (session_id, at)"
    )
  end

  def down, do: execute(~s{DROP TABLE "usage_work_links"})
end
