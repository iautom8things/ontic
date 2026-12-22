defmodule Ontic.Repo.Migrations.DropNodesKindNameKey do
  # ONT3. ONT1 (766bd309) made node names unique per kind and domain with
  # nodes_kind_domain_name_key and kept the old per-kind nodes_kind_name_key
  # one release, since that release's insert named it as its ON CONFLICT
  # target. No code names it now, so it goes. Ontology.insert_node! keeps
  # its cross-domain rule (return the other domain's node of that name)
  # under an advisory lock on kind and name instead.
  #
  # Rolling back recreates it, which fails while one name stands in both
  # domains for one kind. Dedupe those cross-domain names first (merge or
  # rename one side of each pair), then roll back.
  use Ecto.Migration

  # Persisted, so the compiler keeps it without a reader.
  Module.register_attribute(__MODULE__, :delayed_drop, persist: true)
  @delayed_drop "766bd309 (ONT1)"

  def up do
    execute "DROP INDEX IF EXISTS nodes_kind_name_key"
  end

  def down do
    create unique_index(:nodes, [:kind_key, :name_key],
             where: "retired_at IS NULL",
             name: :nodes_kind_name_key
           )
  end
end
