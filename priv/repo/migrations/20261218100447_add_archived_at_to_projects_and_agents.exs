defmodule Ontic.Repo.Migrations.AddArchivedAtToProjectsAndAgents do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :archived_at, :utc_datetime_usec
    end

    create index(:projects, [:archived_at])

    alter table(:agents) do
      add :archived_at, :utc_datetime_usec
    end

    create index(:agents, [:archived_at])
  end
end
