defmodule Ontic.Repo.Migrations.AddRepoFieldsToProjectsAndBwWatch do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :repo_key, :text
      add :repo_node_id, references(:nodes, type: :binary_id, on_delete: :restrict)
      add :rail_pinned, :boolean, null: false, default: true
    end

    create unique_index(:projects, [:repo_key], where: "repo_key IS NOT NULL")
    create index(:projects, [:workdir], where: "workdir IS NOT NULL")
    create index(:projects, [:repo_node_id], where: "repo_node_id IS NOT NULL")

    alter table(:bw_boards) do
      add :watch_on_home, :boolean, null: false, default: true
    end
  end
end
