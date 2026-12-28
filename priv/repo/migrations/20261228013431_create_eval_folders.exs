defmodule Ontic.Repo.Migrations.CreateEvalFolders do
  @moduledoc "The folders of eval tasks the owner added, each for one domain."
  use Ecto.Migration

  def change do
    create table(:eval_folders) do
      add :path, :text, null: false
      add :domain, :text, null: false
      timestamps()
    end

    create unique_index(:eval_folders, [:path, :domain])
  end
end
