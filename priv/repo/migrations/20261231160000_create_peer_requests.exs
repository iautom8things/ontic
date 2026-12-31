defmodule Ontic.Repo.Migrations.CreatePeerRequests do
  use Ecto.Migration

  # What an agent of a linked machine asked this one to do, so that a repeat is not done twice.
  def change do
    create table(:peer_requests, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :instance, :string, null: false
      add :request, :string, null: false
      add :answer, :map
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:peer_requests, [:instance, :request])
    create index(:peer_requests, [:inserted_at])
  end
end
