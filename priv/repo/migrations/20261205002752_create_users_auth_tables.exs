defmodule Ontic.Repo.Migrations.CreateUsersAuthTables do
  # Sign-in for the one owner (ontic.access). users holds the owner's email and
  # the bcrypt hash of the password, never the password. users_tokens holds a
  # session token per signed-in device. Neither table is audited: a sign-in is
  # not a change to the owner's work.
  use Ecto.Migration

  def change do
    create table(:users) do
      add :email, :text, null: false
      add :hashed_password, :text, null: false

      timestamps()
    end

    create table(:users_tokens) do
      add :user_id, references(:users, on_delete: :delete_all), null: false
      add :token, :binary, null: false
      add :context, :text, null: false

      timestamps(updated_at: false)
    end

    create constraint(:users_tokens, :users_tokens_context, check: "context IN ('session')")
    create index(:users_tokens, [:user_id])
    create unique_index(:users_tokens, [:context, :token])
  end
end
