defmodule Ontic.Repo.Migrations.CreateProjectBoards do
  # Stage BW-UI (ontic.web.project.req.board_links). project_boards holds the
  # bw boards the owner linked to a project by hand, beside the ones Ontic finds
  # from the project's folder, repo and config. The ledger revokes DELETE on
  # audited tables, so Unlink stamps unlinked_at and a later Link clears it.
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def change do
    create table(:project_boards) do
      add :project_id, references(:projects, on_delete: :nothing), null: false
      add :board_path, :text, null: false
      add :unlinked_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:project_boards, [:project_id, :board_path])
    create index(:project_boards, [:project_id])

    LedgerMigration.audit_table(:project_boards)
  end
end
