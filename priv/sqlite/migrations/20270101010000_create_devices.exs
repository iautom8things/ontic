defmodule Ontic.Repo.Sqlite.Migrations.CreateDevices do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "devices" (
      "id" TEXT NOT NULL,
      "user_id" TEXT NOT NULL,
      "name" TEXT NOT NULL CONSTRAINT devices_name_limit CHECK (length(name) <= 255),
      "own_name" TEXT CONSTRAINT devices_own_name_limit CHECK (length(own_name) <= 255),
      "inserted_at" TEXT NOT NULL,
      CONSTRAINT "devices_pkey" PRIMARY KEY (id),
      CONSTRAINT "devices_user_id_fkey" FOREIGN KEY (user_id) REFERENCES users(id) ON DELETE CASCADE
    )
    """)

    execute("CREATE INDEX devices_user_id_index ON devices (user_id)")

    execute("""
    ALTER TABLE users_tokens ADD COLUMN "device_id" TEXT
    CONSTRAINT users_tokens_device_id_fkey REFERENCES devices(id) ON DELETE CASCADE
    """)

    execute("ALTER TABLE users_tokens ADD COLUMN \"hashed\" BOOL NOT NULL DEFAULT 0")
    execute("ALTER TABLE users_tokens ADD COLUMN \"last_seen_at\" TEXT")
    execute("CREATE INDEX users_tokens_device_id_index ON users_tokens (device_id)")
    execute(&hash/0)
  end

  # SQLite has no sha256.
  defp hash do
    %{rows: rows} = repo().query!("SELECT id, token FROM users_tokens", [], log: false)

    for [id, token] <- rows do
      hash = {:blob, :crypto.hash(:sha256, token)}
      set = "UPDATE users_tokens SET token = ?, hashed = 1 WHERE id = ?"
      repo().query!(set, [hash, id], log: false)
    end
  end

  def down do
    execute("DELETE FROM users_tokens WHERE hashed")
    execute("DROP INDEX users_tokens_device_id_index")
    execute("ALTER TABLE users_tokens DROP COLUMN device_id")
    execute("ALTER TABLE users_tokens DROP COLUMN hashed")
    execute("ALTER TABLE users_tokens DROP COLUMN last_seen_at")
    execute("DROP TABLE devices")
  end
end
