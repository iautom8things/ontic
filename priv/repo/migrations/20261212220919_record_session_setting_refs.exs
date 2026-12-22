defmodule Ontic.Repo.Migrations.RecordSessionSettingRefs do
  use Ecto.Migration

  alias Ontic.Ledger.Migration

  def change do
    create table(:session_setting_refs) do
      add :session_id, references(:sessions), null: false
      add :project_id, references(:projects)
      add :revision_id, references(:setting_revisions), null: false
      timestamps(updated_at: false)
    end

    create unique_index(:session_setting_refs, [:session_id, :revision_id])
    Migration.audit_table(:session_setting_refs)
    Migration.refuse_updates(:session_setting_refs)
  end
end
