defmodule Ontic.Repo.Migrations.AddStartIdsToWorkers do
  use Ecto.Migration

  # The ids that linked machines gave their starts, kept by both sides, so a start
  # that is sent twice runs once and its result finds the one who asked.
  def change do
    alter table(:workers) do
      add :start_ids, {:array, :binary_id}, null: false, default: []
      add :past_start_ids, {:array, :binary_id}, null: false, default: []
    end

    alter table(:remote_worker_watches) do
      add :start_id, :binary_id
      add :request, :text
      add :answered_at, :utc_datetime_usec
    end
  end
end
