defmodule Ontic.Repo.Migrations.AddWorkerSetupAndStderr do
  use Ecto.Migration

  def change do
    alter table(:workers) do
      add :setup_degraded, :string
      add :setup_log, :text
    end

    alter table(:sessions) do
      add :stderr_tail, :text
    end
  end
end
