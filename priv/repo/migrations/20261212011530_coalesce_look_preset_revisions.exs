defmodule Ontic.Repo.Migrations.CoalesceLookPresetRevisions do
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def change do
    alter table(:look_versions) do
      add :revision, :integer, null: false, default: 0
    end

    create table(:look_preset_revisions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :n, references(:look_versions, column: :n, type: :integer), null: false
      add :revision, :integer, null: false
      add :change_id, references(:changes, type: :binary_id), null: false
      add :who, :text, null: false
      add :what, :text, null: false
      add :ask, :text
      add :via, :text, null: false
      add :diff, :map, null: false
      add :undoes, :integer
      add :restores, :integer
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:look_preset_revisions, [:n, :revision])
    create unique_index(:look_preset_revisions, [:change_id])

    LedgerMigration.audit_table(:look_preset_revisions)
    LedgerMigration.refuse_updates(:look_preset_revisions)
  end
end
