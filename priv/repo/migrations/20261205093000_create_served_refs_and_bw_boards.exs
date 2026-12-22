defmodule Ontic.Repo.Migrations.CreateServedRefsAndBwBoards do
  # Stage B2 (ontic.tools). served_refs records each fact ref a tool handed a
  # session, once per session, turn and ref, for the uncited-turn check and
  # the grader. It is a record beside turns, outside the ledger.
  #
  # bw_boards holds the boards the owner added with Add this board, on top of
  # the configured list. It sits under the ledger, so each add is a change
  # with their name on it.
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def change do
    create table(:served_refs) do
      add :session_id, references(:sessions), null: false
      add :turn_seq, :integer, null: false
      add :ref, :text, null: false
      timestamps(updated_at: false)
    end

    create unique_index(:served_refs, [:session_id, :turn_seq, :ref])

    create table(:bw_boards) do
      add :path, :text, null: false
      timestamps()
    end

    create unique_index(:bw_boards, [:path])

    LedgerMigration.audit_table(:bw_boards)
  end
end
