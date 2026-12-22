defmodule Ontic.Repo.Migrations.CreateDeliveryIntents do
  use Ecto.Migration

  def change do
    create table(:delivery_intents) do
      add :hold_id, :binary_id, null: false
      add :receipt, :text
      timestamps()
    end

    create unique_index(:delivery_intents, [:hold_id])
    Ontic.Ledger.Migration.audit_table(:delivery_intents)

    # Take the referenced-table lock last. Validate after this transaction commits.
    execute "ALTER TABLE delivery_intents ADD CONSTRAINT delivery_intents_hold_id_fkey FOREIGN KEY (hold_id) REFERENCES holds(id) NOT VALID",
            "ALTER TABLE delivery_intents DROP CONSTRAINT delivery_intents_hold_id_fkey"
  end
end
