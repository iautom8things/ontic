defmodule Ontic.Repo.Migrations.CreateEvalSweeps do
  # A timed sweep over an agent's text, and each change it tried (ontic.evals_sweeps).
  use Ecto.Migration

  def change do
    create table(:eval_sweeps) do
      add :agent_id, references(:agents, type: :uuid, on_delete: :delete_all), null: false
      add :suite_id, references(:eval_suites, type: :uuid, on_delete: :delete_all), null: false
      add :schedule_id, references(:schedules, type: :uuid, on_delete: :nilify_all)
      add :parts, {:array, :text}, null: false, default: []
      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:eval_sweeps, [:schedule_id])
    create index(:eval_sweeps, [:agent_id])

    create table(:eval_sweep_changes) do
      add :sweep_id, references(:eval_sweeps, type: :uuid, on_delete: :delete_all), null: false
      add :agent_id, references(:agents, type: :uuid, on_delete: :delete_all), null: false
      add :part, :text, null: false
      add :text_digest, :text, null: false
      add :model, :text, null: false
      add :status, :text, null: false
      add :saved_version, :integer
      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:eval_sweep_changes, :eval_sweep_changes_status,
             check: "status IN ('testing', 'waiting', 'saved', 'skipped', 'dropped')"
           )

    create index(:eval_sweep_changes, [:agent_id, :part])

    create unique_index(:eval_sweep_changes, [:sweep_id],
             where: "status IN ('testing', 'waiting')",
             name: :eval_sweep_changes_one_open
           )

    create table(:eval_sweep_experiments, primary_key: false) do
      add :experiment_id, references(:eval_experiments, type: :uuid, on_delete: :delete_all),
        primary_key: true

      add :change_id, references(:eval_sweep_changes, type: :uuid, on_delete: :delete_all),
        null: false
    end

    create index(:eval_sweep_experiments, [:change_id])
  end
end
