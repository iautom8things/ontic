defmodule Ontic.Repo.Migrations.DropWhatTheLoginTakeoverLeft do
  @moduledoc """
  Each machine reads its own logins (ontic.events.own_login), so nothing reads or writes these any
  more. LetEachMachineReadItsOwnLogins, which runs before this, took what they still said.
  """
  use Ecto.Migration

  # Persisted, so the compiler keeps it without a reader.
  Module.register_attribute(__MODULE__, :delayed_drop, persist: true)
  @delayed_drop "0.2.1238"

  def up do
    drop table(:event_moves)
    drop table(:event_readers)

    alter table(:event_sources) do
      remove :home
      remove :given
      remove :reader
      remove :preferred
      remove :asked_at
    end
  end

  # They come back empty.
  def down do
    alter table(:event_sources) do
      add :home, :text, null: false, default: ""
      add :given, :boolean, null: false, default: false
      add :reader, :text, null: false, default: ""
      add :preferred, :text, null: false, default: ""
      add :asked_at, :utc_datetime_usec
    end

    create table(:event_readers) do
      add :source_id, references(:event_sources, on_delete: :delete_all), null: false
      add :machine, :text, null: false
      add :login, :text, null: false
      timestamps()
      add :missed, :integer, null: false, default: 0
      add :steady_since, :utc_datetime_usec
      add :error, :text
      add :signed_out, :boolean, null: false, default: false
    end

    create unique_index(:event_readers, [:source_id, :machine])

    create table(:event_moves) do
      add :source_id, references(:event_sources, on_delete: :delete_all), null: false
      add :from, :text
      add :to, :text
      add :reason, :text, null: false
      timestamps(updated_at: false)
    end

    create index(:event_moves, [:source_id, :inserted_at])
  end
end
