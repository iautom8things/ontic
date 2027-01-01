defmodule Ontic.Repo.Migrations.CreateDevices do
  # A browser keeps its cookie and stays signed in: only the row holds a hash now. Rows of an older
  # release that serves again say hashed = false, and the next start hashes them
  # (Ontic.Accounts.Devices.settle/0).
  use Ecto.Migration

  def up do
    create table(:devices, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, references(:users, type: :binary_id, on_delete: :delete_all), null: false
      add :name, :string, null: false
      add :own_name, :string
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:devices, [:user_id])

    alter table(:users_tokens) do
      add :device_id, references(:devices, type: :binary_id, on_delete: :delete_all)
      add :hashed, :boolean, null: false, default: false
      add :last_seen_at, :utc_datetime_usec
    end

    create index(:users_tokens, [:device_id])
    execute("UPDATE users_tokens SET token = sha256(token), hashed = true")
  end

  # The tokens themselves are gone, so each browser signs in once more.
  def down do
    execute("DELETE FROM users_tokens WHERE hashed")

    alter table(:users_tokens) do
      remove :device_id
      remove :hashed
      remove :last_seen_at
    end

    drop table(:devices)
  end
end
