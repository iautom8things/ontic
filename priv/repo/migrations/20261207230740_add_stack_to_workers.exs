defmodule Ontic.Repo.Migrations.AddStackToWorkers do
  # WT (ontic.workers.stack_only_when_needed). Whether a worker's worktree
  # gets the repo's running stack: false for one made with STACK=0, kept on
  # the row so a queued worker starts the same way. Rows from before read
  # true, today's setup. Reversible: rolling back drops the column.
  use Ecto.Migration

  def change do
    alter table(:workers) do
      add :stack, :boolean, null: false, default: true
    end
  end
end
