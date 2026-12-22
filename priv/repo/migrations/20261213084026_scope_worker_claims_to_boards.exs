defmodule Ontic.Repo.Migrations.ScopeWorkerClaimsToBoards do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"

    create table(:bw_ticket_keys) do
      add :instance_id, :uuid, null: false

      add :board_uuid, references(:board_identities, with: [instance_id: :instance_id]),
        null: false

      add :ticket_id, :text, null: false
      add :worker_ref, :text, null: false
    end

    create unique_index(:bw_ticket_keys, [:instance_id, :board_uuid, :ticket_id])
    create unique_index(:bw_ticket_keys, [:worker_ref])
    create unique_index(:bw_ticket_keys, [:id, :worker_ref, :ticket_id])

    alter table(:workers) do
      add :ticket_id, :text

      add :ticket_key_id,
          references(:bw_ticket_keys, with: [ticket_ref: :worker_ref, ticket_id: :ticket_id])
    end

    create table(:bw_bridge_mappings) do
      add :ticket_key_id, references(:bw_ticket_keys), null: false
      add :tracker, :text, null: false
      add :external_id, :text, null: false
    end

    create unique_index(:bw_bridge_mappings, [:ticket_key_id, :tracker])
  end

  def down do
    execute "SET LOCAL lock_timeout = '2s'"

    drop table(:bw_bridge_mappings)

    alter table(:workers) do
      remove :ticket_key_id
      remove :ticket_id
    end

    drop table(:bw_ticket_keys)
  end
end
