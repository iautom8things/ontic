defmodule Ontic.Repo.Sqlite.Migrations.AddSiblingsReadAtToThreads do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "threads" ADD COLUMN "siblings_read_at" TEXT))

    execute("""
    UPDATE threads SET siblings_read_at = strftime('%Y-%m-%dT%H:%M:%f000Z', 'now')
    WHERE id IN (SELECT lead_thread_id FROM projects WHERE lead_thread_id IS NOT NULL)
    """)
  end

  def down, do: execute(~s(ALTER TABLE "threads" DROP COLUMN "siblings_read_at"))
end
