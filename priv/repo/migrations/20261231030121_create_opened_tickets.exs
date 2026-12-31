defmodule Ontic.Repo.Migrations.CreateOpenedTickets do
  use Ecto.Migration

  # Which session opened which ticket, for the workbench of its thread. The board has the rest.
  def change do
    create table(:opened_tickets, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :session_id, references(:sessions, type: :binary_id, on_delete: :delete_all),
        null: false

      add :ticket_id, :string, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:opened_tickets, [:session_id, :ticket_id])
  end
end
