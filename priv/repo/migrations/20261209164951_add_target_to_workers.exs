defmodule Ontic.Repo.Migrations.AddTargetToWorkers do
  # W3 (ontic.workers.devbox_target). A worker runs its code either in a
  # local git worktree or in a lane on the devbox, whose name comes from the
  # worker's ref, so no lane column is needed. Rows from before read local.
  # Reversible: rolling back drops the column and its check.
  use Ecto.Migration

  def change do
    alter table(:workers) do
      add :target, :text, null: false, default: "local"
    end

    create constraint(:workers, :workers_target_check, check: "target IN ('local', 'devbox')")
  end
end
