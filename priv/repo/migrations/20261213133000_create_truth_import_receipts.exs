defmodule Ontic.Repo.Migrations.CreateTruthImportReceipts do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '3s'"

    create table(:truth_import_receipts) do
      add :project_id, :binary_id, null: false
      add :publisher, :text, null: false
      add :ref, :text, null: false
      add :fact_id, :binary_id
      add :source_id, :binary_id
      add :created, :boolean, null: false, default: false
      add :proposal_retired_at, :utc_datetime_usec
      add :withdrawn, :boolean, null: false, default: false
      timestamps()
    end

    create unique_index(:truth_import_receipts, [:project_id, :publisher, :ref])
    create index(:truth_import_receipts, [:fact_id])

    execute """
    ALTER TABLE truth_import_receipts
      ADD CONSTRAINT truth_import_receipts_project_id_fkey
        FOREIGN KEY (project_id) REFERENCES projects(id) NOT VALID,
      ADD CONSTRAINT truth_import_receipts_fact_id_fkey
        FOREIGN KEY (fact_id) REFERENCES facts(id) NOT VALID,
      ADD CONSTRAINT truth_import_receipts_source_id_fkey
        FOREIGN KEY (source_id) REFERENCES sources(id) NOT VALID
    """
  end

  def down do
    execute "SET LOCAL lock_timeout = '3s'"
    drop table(:truth_import_receipts)
  end
end
