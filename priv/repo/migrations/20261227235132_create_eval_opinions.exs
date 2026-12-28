defmodule Ontic.Repo.Migrations.CreateEvalOpinions do
  # What a judge said about two trials (ontic.evals_judge.trials).
  use Ecto.Migration

  def change do
    create table(:eval_opinions) do
      add :a_trial_id, references(:eval_trials, on_delete: :delete_all), null: false
      add :b_trial_id, references(:eval_trials, on_delete: :delete_all), null: false
      add :harness, :text, null: false
      add :model, :text, null: false
      add :version, :text
      add :prompt, :text, null: false
      add :lean, :text
      add :why, :text
      add :silent, :text
      add :note, :text
      timestamps(updated_at: false)
    end

    create index(:eval_opinions, [:a_trial_id])
    create index(:eval_opinions, [:b_trial_id])
  end
end
