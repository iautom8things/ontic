defmodule Ontic.Repo.Migrations.AddWorktreeRepoToThreads do
  use Ecto.Migration

  # The repo of a thread's worktree, once the thread moved to another project.
  def change do
    alter table(:threads) do
      add :worktree_repo, :text
    end
  end
end
