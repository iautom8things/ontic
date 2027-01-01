defmodule Ontic.Repo.Migrations.CountFailedPrChecks do
  # How many checks of a pull request in a row got no answer (Ontic.PrWatcher.Poller).
  use Ecto.Migration

  def change do
    alter table(:pr_watches) do
      add :failed_checks, :integer, null: false, default: 0
    end
  end
end
