defmodule Ontic.Repo.Migrations.AddBoardIdentities do
  use Ecto.Migration

  def up do
    execute "SET LOCAL lock_timeout = '2s'"

    create table(:board_identities) do
      add :instance_id, references(:instances), null: false
      add :common_dir, :text, null: false
      add :fingerprint, :text, null: false
    end

    create unique_index(:board_identities, [:instance_id, :common_dir, :fingerprint])
    create unique_index(:board_identities, [:instance_id, :id])
  end

  def down do
    execute "SET LOCAL lock_timeout = '2s'"

    drop table(:board_identities)
  end
end
