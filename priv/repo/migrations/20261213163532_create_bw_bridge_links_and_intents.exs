defmodule Ontic.Repo.Migrations.CreateBwBridgeLinksAndIntents do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"

    create table(:bw_bridge_links) do
      add :board_uuid, :binary_id, null: false
      add :domain, :text, null: false
      add :tracker, :text, null: false
      add :external_id, :text, null: false
      add :mapping_id, :binary_id
      add :baseline, :text, null: false
      add :approved, :boolean, default: false, null: false
      add :unlinked, :boolean, default: false, null: false
    end

    create unique_index(:bw_bridge_links, [:board_uuid, :tracker, :external_id],
             name: :bw_bridge_issue
           )

    create unique_index(:bw_bridge_links, [:mapping_id])

    create table(:bw_bridge_intents) do
      add :link_id, :binary_id, null: false
      add :title, :text, null: false
    end

    create unique_index(:bw_bridge_intents, [:link_id])

    execute """
    ALTER TABLE bw_bridge_links
      ADD CONSTRAINT bw_bridge_links_board_uuid_fkey
        FOREIGN KEY (board_uuid) REFERENCES board_identities(id) NOT VALID,
      ADD CONSTRAINT bw_bridge_links_mapping_id_fkey
        FOREIGN KEY (mapping_id) REFERENCES bw_bridge_mappings(id) NOT VALID
    """

    execute """
    ALTER TABLE bw_bridge_intents
      ADD CONSTRAINT bw_bridge_intents_link_id_fkey
        FOREIGN KEY (link_id) REFERENCES bw_bridge_links(id) NOT VALID
    """
  end

  def down do
    execute "SET LOCAL lock_timeout = '2s'"
    drop table(:bw_bridge_intents)
    drop table(:bw_bridge_links)
  end
end
