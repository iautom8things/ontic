defmodule Ontic.Repo.Migrations.CreateEventDeliveries do
  @moduledoc """
  The messages that wake a place for the events it subscribes to (ontic.events.group), and which
  one told each match. Unaudited, like the other event tables. The words in kind and status have
  no check, since SQLite can't widen one later.
  """
  use Ecto.Migration

  def change do
    create table(:event_deliveries) do
      add :subscription_id, references(:event_subscriptions, on_delete: :delete_all), null: false
      add :kind, :text, null: false
      add :status, :text, null: false, default: "waiting"
      add :due_at, :utc_datetime_usec, null: false
      add :reason, :text
      add :turn_id, :uuid
      timestamps()
    end

    create index(:event_deliveries, [:subscription_id, :status])

    alter table(:event_matches) do
      add :delivery_id, references(:event_deliveries, on_delete: :nilify_all)
    end

    create index(:event_matches, [:delivery_id])
  end
end
