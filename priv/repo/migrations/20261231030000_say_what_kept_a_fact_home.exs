defmodule Ontic.Repo.Migrations.SayWhatKeptAFactHome do
  # The rule of the secret scan that stopped a fact. A row from before has none and counts as
  # not scanned, so its fact is scanned once more. An older release ignores it.
  use Ecto.Migration

  def change do
    alter table(:fact_sync_held) do
      add :rule, :text
    end
  end
end
