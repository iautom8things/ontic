defmodule Ontic.Repo.Migrations.AddFromBranchToWorkers do
  # The branch a worker's own new branch begins at. A queued start keeps it.
  use Ecto.Migration

  def change do
    alter table(:workers) do
      add :from_branch, :text
    end
  end
end
