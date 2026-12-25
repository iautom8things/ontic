defmodule Ontic.Fixtures.SampleSqliteUpgrade do
  # The two shapes a later SQLite migration takes: a new column, and a table built
  # again to change its check. The upgrade test runs it on an older file.
  use Ecto.Migration

  def up do
    alter table(:agents) do
      add :motto, :text
      add :quiet, :bool, null: false, default: false
      add :badges, :json_text
    end

    execute(fn -> Ontic.Ledger.Triggers.drop!(repo()) end)

    execute("""
    CREATE TABLE "new_thread_groups" (
      "id" TEXT NOT NULL,
      "name" TEXT NOT NULL,
      "collapsed" BOOL NOT NULL DEFAULT 0,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "thread_groups_pkey" PRIMARY KEY (id),
      CONSTRAINT "thread_groups_name_length" CHECK (length(name) BETWEEN 1 AND 100)
    )
    """)

    execute(
      "INSERT INTO new_thread_groups SELECT id, name, collapsed, inserted_at, updated_at FROM thread_groups"
    )

    drop table(:thread_groups)
    rename table(:new_thread_groups), to: table(:thread_groups)
  end
end
