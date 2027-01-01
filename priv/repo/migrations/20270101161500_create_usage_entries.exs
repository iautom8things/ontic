defmodule Ontic.Repo.Migrations.CreateUsageEntries do
  # Usage in quarters of an hour (Ontic.Usage.Entries). It can be made again from the turns,
  # so no trigger of the ledger is on it.
  use Ecto.Migration

  def change do
    create table(:usage_entries, primary_key: false) do
      add :id, :text, primary_key: true
      add :bucket_at, :utc_datetime_usec, null: false
      add :session_id, references(:sessions, type: :binary_id, on_delete: :nilify_all)
      add :harness, :text, null: false
      add :source_session_id, :text
      add :profile, :text
      add :domain, :text
      add :account_key, :text
      add :model, :text
      add :tier, :text
      add :band, :text
      add :assumed, :boolean, null: false, default: false
      add :filled, :boolean, null: false, default: false
      add :turns, :integer, null: false, default: 0

      for column <-
            ~w(input output cache_read cache_write cache_write_5m cache_write_1h thinking)a,
          do: add(column, :bigint, null: false, default: 0)

      add :reported_usd, :float
      timestamps(type: :utc_datetime_usec)
    end

    create index(:usage_entries, [:session_id, :bucket_at])
    create index(:usage_entries, [:bucket_at])

    alter table(:turns) do
      add :usage_counted, :text
    end

    create index(:turns, [:ended_at],
             where: "usage_counted IS NULL",
             name: :turns_not_counted_index
           )
  end
end
