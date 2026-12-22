defmodule Ontic.Repo.Migrations.AddTitleToSessions do
  use Ecto.Migration

  def change do
    alter table(:sessions) do
      add :title, :string, size: 120
    end
  end
end
