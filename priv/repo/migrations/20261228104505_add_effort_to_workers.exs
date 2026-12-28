defmodule Ontic.Repo.Migrations.AddEffortToWorkers do
  # The effort a start named. A queued start and a Retry keep it.
  use Ecto.Migration

  def change do
    alter table(:workers) do
      add :effort, :text
    end
  end
end
