defmodule Ontic.Repo.Migrations.AddProjectFolder do
  # A project whose slug changed keeps its folders on disk under this name
  # (ontic.web.project.req.project_form). Null while the slug names them.
  use Ecto.Migration

  def change do
    alter table(:projects) do
      add :folder, :text
    end
  end
end
