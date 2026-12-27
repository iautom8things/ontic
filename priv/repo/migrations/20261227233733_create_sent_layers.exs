defmodule Ontic.Repo.Migrations.CreateSentLayers do
  # What Ontic sent a session, layer by layer (ontic.evals.layers_saved). A text
  # is saved once by its digest, however many sessions got it.
  use Ecto.Migration

  def change do
    create table(:layer_texts, primary_key: false) do
      add :digest, :text, primary_key: true
      add :text, :text, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create table(:sent_layers, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :session_id, references(:sessions, type: :uuid, on_delete: :delete_all), null: false
      add :turn, :integer, null: false
      add :position, :integer, null: false
      add :name, :text, null: false
      add :digest, :text, null: false
      add :bytes, :integer, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create unique_index(:sent_layers, [:session_id, :turn, :name, :position])
  end
end
