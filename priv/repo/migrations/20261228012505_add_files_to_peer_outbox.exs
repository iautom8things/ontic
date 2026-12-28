defmodule Ontic.Repo.Migrations.AddFilesToPeerOutbox do
  use Ecto.Migration

  def change do
    alter table(:peer_outbox) do
      add :files, {:array, :map}
      add :files_wait, :boolean, null: false, default: false
    end
  end
end
