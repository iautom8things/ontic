defmodule Ontic.Repo.Migrations.AddSharedDocs do
  use Ecto.Migration

  def change do
    create table(:shared_docs) do
      add :project_id, references(:projects), null: false
      add :name, :text, null: false
      add :sha256, :text, null: false
      add :bytes, :integer, null: false
      add :agent_id, references(:agents), null: false
      add :session_id, references(:sessions), null: false
      add :turn_seq, :integer, null: false
      add :written_at, :utc_datetime_usec, null: false

      timestamps()
    end

    create unique_index(:shared_docs, [:project_id, :name])
    Ontic.Ledger.Migration.audit_table(:shared_docs)
  end
end
