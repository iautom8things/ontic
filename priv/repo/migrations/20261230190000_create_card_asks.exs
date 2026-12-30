defmodule Ontic.Repo.Migrations.CreateCardAsks do
  @moduledoc """
  What the owner asked about a card and what came back (ontic.attention.card_asks). Unaudited,
  since it changes nothing. The words in status have no check, since SQLite can't widen one later.
  """
  use Ecto.Migration

  def change do
    create table(:card_asks) do
      add :card, :text, null: false
      add :n, :integer, null: false
      add :hold_id, :uuid
      add :domain, :text, null: false
      add :digest, :text
      add :question, :text, null: false
      add :reply, :text
      add :reads, {:array, :text}, null: false, default: []
      add :status, :text, null: false
      add :error, :text
      add :harness, :text, null: false
      add :profile, :text, null: false
      add :model, :text
      add :revision, :integer
      add :asked_by, :text, null: false
      timestamps()
    end

    create unique_index(:card_asks, [:card, :n])

    # One question at a time for a card.
    create unique_index(:card_asks, [:card], where: "status = 'thinking'")

    create index(:card_asks, [:inserted_at])
  end
end
