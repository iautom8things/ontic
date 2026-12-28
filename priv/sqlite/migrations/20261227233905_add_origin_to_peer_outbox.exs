defmodule Ontic.Repo.Sqlite.Migrations.AddOriginToPeerOutbox do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("ALTER TABLE peer_outbox ADD COLUMN origin_instance TEXT")
    execute("ALTER TABLE peer_outbox ADD COLUMN origin_ref TEXT")
  end

  def down do
    execute("ALTER TABLE peer_outbox DROP COLUMN origin_ref")
    execute("ALTER TABLE peer_outbox DROP COLUMN origin_instance")
  end
end
