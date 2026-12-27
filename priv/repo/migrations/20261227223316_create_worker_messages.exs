defmodule Ontic.Repo.Migrations.CreateWorkerMessages do
  # Messages that wait for a worker which has no session yet, or no free place.
  use Ecto.Migration

  def change do
    create table(:worker_messages, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :ticket_ref, :text, null: false
      add :message_id, :text, null: false
      add :sender_session_id, :uuid, null: false
      add :sender_instance, :text
      add :sender_name, :text
      add :work_sender_name, :text
      add :via, :text, null: false
      add :text, :text, null: false
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:worker_messages, [:ticket_ref, :message_id])
  end
end
