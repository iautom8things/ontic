defmodule Ontic.Repo.Migrations.KeepWhatLinkedMachinesSaid do
  # The review and the end of a fact that came from a linked machine and do not count here yet
  # (Ontic.Ontology.Sync.Said). Empty until the owner turns "Linked facts count as confirmed" off.
  # An older release does not read it, and takes such a fact from the linked machine once more.
  use Ecto.Migration

  def change do
    create table(:fact_sync_said, primary_key: false) do
      add :fact_id, references(:facts), primary_key: true
      add :machine, :text, null: false
      add :review_rev, :bigint
      add :review, :map
      add :life_rev, :bigint
      add :life, :map
    end
  end
end
