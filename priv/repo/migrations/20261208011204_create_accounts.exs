defmodule Ontic.Repo.Migrations.CreateAccounts do
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def change do
    create table(:accounts) do
      add :system, :text, null: false
      add :workspace, :text
      add :external_id, :text, null: false
      add :is_bot, :boolean, null: false, default: false
      add :node_id, references(:nodes)
      add :first_seen, :utc_datetime_usec, null: false
      add :last_seen, :utc_datetime_usec, null: false
      timestamps()
    end

    create constraint(:accounts, :accounts_system, check: "system IN ('slack_user', 'slack_bot')")
    create unique_index(:accounts, [:system, :workspace, :external_id], nulls_distinct: false)
    LedgerMigration.audit_table(:accounts)

    alter table(:fact_candidates) do
      add :author_account_id, references(:accounts)
    end

    alter table(:sources) do
      add :author_account_id, references(:accounts)
    end
  end
end
