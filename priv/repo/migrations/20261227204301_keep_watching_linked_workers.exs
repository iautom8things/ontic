defmodule Ontic.Repo.Migrations.KeepWatchingLinkedWorkers do
  use Ecto.Migration

  # The turn a starter last heard of, so a worker's next round is told too, and
  # when it asked for a stop that its machine has not taken yet.
  def change do
    alter table(:remote_worker_watches) do
      add :told, :text
      add :stop_asked_at, :utc_datetime_usec
    end
  end
end
