defmodule Ontic.Repo.Migrations.AddConnectedToEventSources do
  # Whether the owner connected this login (ontic.events.connect). No service was registered
  # before, so no row stands to be asked about. An older release ignores it.
  use Ecto.Migration

  def change do
    alter table(:event_sources) do
      add :connected, :boolean, null: false, default: false
    end
  end
end
