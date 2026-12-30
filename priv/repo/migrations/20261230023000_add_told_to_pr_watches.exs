defmodule Ontic.Repo.Migrations.AddToldToPrWatches do
  # What a watch already told its target about the open pull request (Ontic.PrWatcher.News).
  # Null on a watch from before: it starts from its stored state. An older release ignores it.
  use Ecto.Migration

  def change do
    alter table(:pr_watches) do
      add :told, :map
    end
  end
end
