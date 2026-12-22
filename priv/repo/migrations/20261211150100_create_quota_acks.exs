defmodule Ontic.Repo.Migrations.CreateQuotaAcks do
  # USAGE_GUARD1 (ontic.web.threads.req.composer_quota). A quota ack records
  # that the owner hid a thread's quota line: the key names the harness, the
  # profile and the window, and the marker the reset and the level they hid,
  # so the line shows again after the reset or when the level rises. It is
  # its own table, not a kind of attention_acks, so the release before it
  # never meets a row it cannot read.
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def change do
    create table(:quota_acks) do
      add :key, :text, null: false
      add :marker, :text, null: false
      timestamps()
    end

    create unique_index(:quota_acks, [:key])

    LedgerMigration.audit_table(:quota_acks)
  end
end
