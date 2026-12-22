defmodule Ontic.Repo.Migrations.CreateAttentionAcks do
  # Stage D2 (ontic.attention). attention_acks records that the owner settled a
  # bw or Slack row on home: the kind, the key (board and ticket, or the
  # Slack channel or DM id) and the newest marker the row showed. Ontic
  # cannot mark a Slack message read without a gated mcpd write, so the ack
  # is what keeps a settled row out of the index until a newer marker
  # arrives. Pointers only: no ticket or message text.
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def change do
    create table(:attention_acks) do
      add :kind, :text, null: false
      add :key, :text, null: false
      add :marker, :text, null: false
      timestamps()
    end

    create unique_index(:attention_acks, [:kind, :key])
    create constraint(:attention_acks, :attention_acks_kind, check: "kind IN ('bw', 'slack')")

    LedgerMigration.audit_table(:attention_acks)
  end
end
