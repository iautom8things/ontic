defmodule Ontic.Repo.Migrations.AddAllowWorkProfilesToProjects do
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :allow_work_profiles, :boolean, null: false, default: false
    end
  end
end
