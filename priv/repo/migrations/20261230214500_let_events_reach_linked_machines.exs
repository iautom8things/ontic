defmodule Ontic.Repo.Migrations.LetEventsReachLinkedMachines do
  @moduledoc """
  Events for a place on another machine (ontic.events.linked). A source names the machine that
  reads it, "" for this one. A subscription has an id that says nothing, under which the reader
  knows it. The reader keeps those wishes and an outbox of the events for them.
  """
  use Ecto.Migration

  def change do
    alter table(:event_sources) do
      add :machine, :text, null: false, default: ""
    end

    alter table(:event_subscriptions) do
      add :wish_id, :uuid
    end

    create table(:event_wishes) do
      add :source_id, references(:event_sources, on_delete: :delete_all), null: false
      add :machine, :text, null: false
      add :wish, :text, null: false
      add :filter, :map, null: false
      add :text, :boolean, null: false, default: false
      add :status, :text, null: false, default: "starting"
      add :asked_at, :utc_datetime_usec, null: false
      timestamps()
    end

    create unique_index(:event_wishes, [:source_id, :machine, :wish])

    create table(:peer_event_outbox) do
      add :source_id, references(:event_sources, on_delete: :delete_all), null: false
      add :machine, :text, null: false
      add :event, :map, null: false
      timestamps(updated_at: false)
    end

    create index(:peer_event_outbox, [:source_id, :machine])
  end
end
