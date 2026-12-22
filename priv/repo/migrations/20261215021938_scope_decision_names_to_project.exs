defmodule Ontic.Repo.Migrations.ScopeDecisionNamesToProject do
  use Ecto.Migration

  # ONT1 removed the named conflict target. Inserts use ON CONFLICT DO NOTHING.
  Module.register_attribute(__MODULE__, :delayed_drop, persist: true)
  @delayed_drop "766bd309 (ONT1)"

  def up do
    create unique_index(:nodes, [:kind_key, :domain, :name_key],
             where: "retired_at IS NULL AND (kind_key <> 'decision' OR project_id IS NULL)",
             name: :nodes_unscoped_name_key
           )

    create unique_index(:nodes, [:project_id, :domain, :name_key],
             where: "retired_at IS NULL AND kind_key = 'decision' AND project_id IS NOT NULL",
             name: :nodes_decision_name_key
           )

    drop index(:nodes, [:kind_key, :domain, :name_key], name: :nodes_kind_domain_name_key)
  end

  # Resolve repeated decision names before reverting to domain-wide uniqueness.
  def down do
    create unique_index(:nodes, [:kind_key, :domain, :name_key],
             where: "retired_at IS NULL",
             name: :nodes_kind_domain_name_key
           )

    drop index(:nodes, [:project_id, :domain, :name_key], name: :nodes_decision_name_key)
    drop index(:nodes, [:kind_key, :domain, :name_key], name: :nodes_unscoped_name_key)
  end
end
