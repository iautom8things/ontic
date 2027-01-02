defmodule Ontic.Repo.Migrations.AddRanToTurns do
  # What a helper's turn ran on before the owner picked another model for it. An older
  # release ignores it, and nil means what the session's row says.
  use Ecto.Migration

  def change do
    alter table(:turns) do
      add :ran, :map
    end
  end
end
