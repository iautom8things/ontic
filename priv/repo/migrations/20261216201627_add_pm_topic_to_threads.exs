defmodule Ontic.Repo.Migrations.AddPmTopicToThreads do
  use Ecto.Migration

  def change do
    alter table(:threads) do
      add :pm_topic, :text
    end

    create unique_index(:threads, [:project_id, :agent_id, :pm_topic],
             where: "pm_topic IS NOT NULL"
           )
  end
end
