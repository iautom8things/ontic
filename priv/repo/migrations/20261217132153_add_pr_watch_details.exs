defmodule Ontic.Repo.Migrations.AddPrWatchDetails do
  # Stores rich UI-facing PR details, separate details_hash for live progress
  # broadcasts, last_succeeded_at / state_changed_at timestamps, durable
  # pending_delivery reservation state, and merge_reconcile_pending recovery
  # flag. Additive only; reversible by dropping columns and index.
  use Ecto.Migration

  def change do
    alter table(:pr_watches) do
      add :details, :map, null: false, default: %{}
      add :details_hash, :text
      add :last_succeeded_at, :utc_datetime_usec
      add :state_changed_at, :utc_datetime_usec
      add :pending_delivery, :map
      add :merge_reconcile_pending, :boolean, null: false, default: false
    end

    create index(:pr_watches, [:updated_at],
             where: "merge_reconcile_pending = true",
             name: :pr_watches_merge_reconcile_pending_idx
           )
  end
end
