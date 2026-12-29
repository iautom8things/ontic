defmodule Ontic.Repo.Migrations.AddStopDetailToTurns do
  # The words of the error a turn ended with, screened for secrets and cut. An older
  # release ignores it, and a turn from before it has none.
  use Ecto.Migration

  def change do
    alter table(:turns) do
      add :stop_detail, :text
    end
  end
end
