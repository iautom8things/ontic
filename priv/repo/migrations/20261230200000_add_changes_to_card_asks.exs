defmodule Ontic.Repo.Migrations.AddChangesToCardAsks do
  @moduledoc "The text an answer about a draft suggests (ontic.attention.draft_asks)."
  use Ecto.Migration

  def change do
    alter table(:card_asks) do
      add :changes, :map
    end
  end
end
