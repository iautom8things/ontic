defmodule Ontic.Repo.Sqlite.Migrations.AddFilesToPeerOutbox do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute(~s(ALTER TABLE "peer_outbox" ADD COLUMN "files" JSON_TEXT_LIST))
    execute(~s(ALTER TABLE "peer_outbox" ADD COLUMN "files_wait" BOOL NOT NULL DEFAULT 0))
  end

  def down do
    execute("ALTER TABLE peer_outbox DROP COLUMN files_wait")
    execute("ALTER TABLE peer_outbox DROP COLUMN files")
  end
end
