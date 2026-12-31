defmodule Ontic.Repo.Migrations.LetACouncilSitOnOtherMachines do
  use Ecto.Migration

  def change do
    alter table(:away_helpers) do
      add :council_id, :binary_id
      add :council_topic, :text
      add :council_role, :text
      add :council_position, :integer
      add :council_outcome, :string
      add :council_answer_text, :text
      add :why, :text
    end

    create index(:away_helpers, [:council_id])
  end
end
