defmodule Ontic.Repo.Migrations.AddThreadWorktrees do
  # DEV2 (ontic.worktrees.thread_binding). A thread made from a project's
  # Worktrees tab is bound to one git worktree for life: its sessions run
  # there. worktree_state follows the async setup (pending, ready, failed)
  # and worktree_error keeps the setup's words when it failed. The partial
  # indexes serve the one-live-session-per-worktree check and Cmd K.
  # Reversible: rolling back drops the columns and indexes.
  use Ecto.Migration

  def change do
    alter table(:threads) do
      add :worktree, :text
      add :worktree_branch, :text
      add :worktree_state, :text
      add :worktree_error, :text
    end

    create constraint(:threads, :threads_worktree_state,
             check: "worktree_state IN ('pending', 'ready', 'failed')"
           )

    create index(:threads, [:worktree], where: "worktree IS NOT NULL")
    create index(:workers, [:worktree], where: "worktree IS NOT NULL")
  end
end
