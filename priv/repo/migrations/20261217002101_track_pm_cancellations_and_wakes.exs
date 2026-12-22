defmodule Ontic.Repo.Migrations.TrackPmCancellationsAndWakes do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"

    alter table(:pm_commitments) do
      add :cancelled_at, :utc_datetime_usec
      add :approved, :boolean, null: false, default: false
    end

    create table(:pm_wakes, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :key, :text, null: false
      add :attempts, :integer, null: false
      add :retry_at, :utc_datetime_usec, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:pm_wakes, [:key])
  end

  def down do
    execute "SET LOCAL lock_timeout = '2s'"
    drop table(:pm_wakes)

    alter table(:pm_commitments) do
      remove :cancelled_at
      remove :approved
    end
  end
end
