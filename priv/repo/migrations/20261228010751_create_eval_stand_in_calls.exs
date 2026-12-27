defmodule Ontic.Repo.Migrations.CreateEvalStandInCalls do
  # What marks a session as a trial, and each call of Ontic's tools that a trial tried
  # (Ontic.Evals.StandIns).
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :stand_ins, :map
    end

    create table(:eval_stand_in_calls, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :session_id, references(:sessions, type: :uuid, on_delete: :delete_all), null: false
      add :turn, :integer, null: false
      add :tool, :text, null: false
      add :arguments, :map, null: false, default: %{}
      add :outcome, :text, null: false
      add :answer, :map, null: false, default: %{}
      timestamps(type: :utc_datetime_usec)
    end

    create index(:eval_stand_in_calls, [:session_id, :inserted_at])

    create constraint(:eval_stand_in_calls, :eval_stand_in_calls_outcome,
             check: "outcome IN ('answered', 'refused', 'no_answer', 'not_held')"
           )
  end
end
