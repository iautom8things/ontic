defmodule Ontic.Repo.Migrations.CreateEventSubscriptions do
  @moduledoc """
  Subscriptions to events of other services (ontic.events): the sources Ontic reads, who wants
  what of them, the events it has seen and which subscription each one matched. Unaudited, like
  watches. The words in target_type and status have no check, since SQLite can't widen one later.
  """
  use Ecto.Migration

  def change do
    create table(:event_sources) do
      add :provider, :text, null: false
      add :workspace, :text, null: false
      add :login, :text, null: false
      add :domain, :text, null: false
      add :cursor, :map, null: false
      add :version, :integer, null: false, default: 0
      add :read_at, :utc_datetime_usec
      add :error, :text
      add :wait_until, :utc_datetime_usec
      timestamps()
    end

    create constraint(:event_sources, :event_sources_domain,
             check: "domain IN ('work', 'personal')"
           )

    create unique_index(:event_sources, [:provider, :workspace, :login, :domain])

    create table(:event_subscriptions) do
      add :source_id, references(:event_sources, on_delete: :delete_all), null: false
      add :target_type, :text, null: false
      add :target_id, :text, null: false
      add :created_by_session_id, :uuid
      add :filter, :map, null: false
      add :status, :text, null: false, default: "starting"
      add :end_reason, :text
      add :ended_at, :utc_datetime_usec
      timestamps()
    end

    create index(:event_subscriptions, [:source_id, :status])
    create index(:event_subscriptions, [:target_type, :target_id])

    create table(:event_records) do
      add :source_id, references(:event_sources, on_delete: :delete_all), null: false
      add :key, :text, null: false
      add :at, :utc_datetime_usec, null: false
      add :kind, :text
      add :resource, :text
      add :subject, :text
      add :actor, :text
      add :outside, :boolean
      add :text, :text
      add :url, :text
      timestamps(updated_at: false)
    end

    create unique_index(:event_records, [:source_id, :key])
    create index(:event_records, [:inserted_at])

    create table(:event_matches) do
      add :subscription_id, references(:event_subscriptions, on_delete: :delete_all), null: false
      add :record_id, references(:event_records, on_delete: :delete_all), null: false
      timestamps(updated_at: false)
    end

    create unique_index(:event_matches, [:subscription_id, :record_id])
    create index(:event_matches, [:record_id])
  end
end
