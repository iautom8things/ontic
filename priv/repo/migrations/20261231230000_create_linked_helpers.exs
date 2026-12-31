defmodule Ontic.Repo.Migrations.CreateLinkedHelpers do
  use Ecto.Migration

  def change do
    # Helpers that an agent here asked on a linked machine.
    create table(:away_helpers, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :instance, :string, null: false
      add :session_id, :binary_id
      add :parent_session_id, :binary_id, null: false
      add :domain, :string, null: false
      add :status, :string, null: false
      add :label, :string
      add :title, :string
      add :harness, :string
      add :profile, :string
      add :ended_at, :utc_datetime_usec
      timestamps(type: :utc_datetime_usec)
    end

    create index(:away_helpers, [:parent_session_id])
    create index(:away_helpers, [:session_id])

    # Helpers here that an agent of a linked machine asked. The id is its session's.
    create table(:guest_helpers, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :request, :binary_id, null: false
      add :instance, :string, null: false
      add :domain, :string, null: false
      add :asker_session_id, :binary_id, null: false
      add :asker, :string
      add :told_at, :utc_datetime_usec
      add :inserted_at, :utc_datetime_usec, null: false
    end
  end
end
