defmodule Ontic.Repo.Migrations.AddRetainedToTurnTruthRefs do
  use Ecto.Migration

  def change do
    execute "SET LOCAL lock_timeout = '3s'", "SET LOCAL lock_timeout = '3s'"

    alter table(:turn_truth_refs) do
      add :retained, :boolean, default: false, null: false
    end
  end
end
