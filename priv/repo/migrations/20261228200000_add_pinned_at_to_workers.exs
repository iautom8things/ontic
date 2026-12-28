defmodule Ontic.Repo.Migrations.AddPinnedAtToWorkers do
  # When the owner pinned a worker's row. An older release ignores it.
  use Ecto.Migration

  def change do
    alter table(:workers) do
      add :pinned_at, :utc_datetime_usec
    end
  end
end
