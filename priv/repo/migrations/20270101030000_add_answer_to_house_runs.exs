defmodule Ontic.Repo.Migrations.AddAnswerToHouseRuns do
  use Ecto.Migration

  def change do
    alter table(:house_runs) do
      add :answer, :string
    end
  end
end
