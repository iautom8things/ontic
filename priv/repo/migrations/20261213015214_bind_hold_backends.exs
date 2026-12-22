defmodule Ontic.Repo.Migrations.BindHoldBackends do
  use Ecto.Migration

  def change do
    execute "ALTER TABLE delivery_intents VALIDATE CONSTRAINT delivery_intents_hold_id_fkey",
            "SELECT 1"

    alter table(:holds) do
      add :backend, :text, null: false, default: "mcpd"
    end
  end
end
