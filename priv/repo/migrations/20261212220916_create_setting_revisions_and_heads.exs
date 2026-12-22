defmodule Ontic.Repo.Migrations.CreateSettingRevisionsAndHeads do
  use Ecto.Migration

  alias Ontic.Ledger.Migration

  def change do
    create table(:setting_revisions) do
      add :scope, :text, null: false
      add :project_id, references(:projects)
      add :version, :integer, null: false
      add :values, :map, null: false
      add :change_id, references(:changes), null: false
      timestamps(updated_at: false)
    end

    create unique_index(:setting_revisions, [:scope, :version])
    create unique_index(:setting_revisions, [:id, :scope])
    create constraint(:setting_revisions, :positive_version, check: "version > 0")
    Migration.audit_table(:setting_revisions, exclude: [:values])
    Migration.refuse_updates(:setting_revisions)

    create table(:setting_heads) do
      add :scope, :text, null: false
      add :project_id, references(:projects)
      add :revision_id, references(:setting_revisions, with: [scope: :scope]), null: false
      timestamps()
    end

    create unique_index(:setting_heads, [:scope])
    Migration.audit_table(:setting_heads)

    for table <- [:setting_revisions, :setting_heads] do
      create constraint(table, :valid_scope,
               check: "scope = COALESCE(project_id::text, 'workspace')"
             )
    end
  end
end
