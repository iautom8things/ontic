defmodule Ontic.Repo.Migrations.AddServiceTierToThreadsAndSessions do
  use Ecto.Migration

  # The Codex service tier a thread picked (nil for the model's default),
  # and the one each session ran at, so a switch divider can name it.
  def up do
    alter table(:threads) do
      add :service_tier, :string
    end

    # if_not_exists: a test that migrates part way adds it early.
    alter table(:sessions) do
      add_if_not_exists :service_tier, :string
    end
  end

  def down do
    alter table(:sessions) do
      remove_if_exists :service_tier, :string
    end

    alter table(:threads) do
      remove :service_tier
    end
  end
end
