defmodule Ontic.Repo.Migrations.AddSentByAgentToFactCandidates do
  use Ecto.Migration

  def change do
    alter table(:fact_candidates) do
      add :sent_by_agent, :boolean, null: false, default: false
    end
  end
end
