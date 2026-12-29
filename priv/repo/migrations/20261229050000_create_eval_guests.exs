defmodule Ontic.Repo.Migrations.CreateEvalGuests do
  # The trials that run here for a linked machine (Ontic.Evals.Guests).
  use Ecto.Migration

  def change do
    create table(:eval_guests, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :peer, :text, null: false
      add :domain, :text, null: false
      add :experiment_id, :uuid, null: false
      add :state, :text, null: false
      add :session_id, :uuid
      add :result, :map
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:eval_guests, :eval_guests_domain, check: "domain IN ('work', 'personal')")

    create constraint(:eval_guests, :eval_guests_state,
             check: "state IN ('accepted', 'running', 'ended', 'taken', 'stopped')"
           )
  end
end
