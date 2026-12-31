defmodule Ontic.Repo.Migrations.LetEventsSayWhatWasNotTold do
  @moduledoc """
  A subscription counts the posts of its own login that woke nobody, and a source keeps the time
  it may have missed (ontic.events.echoes, ontic.events.gap).
  """
  use Ecto.Migration

  def change do
    alter table(:event_subscriptions) do
      add :echoes, :integer, null: false, default: 0
    end

    alter table(:event_wishes) do
      add :echoes, :integer, null: false, default: 0
    end

    alter table(:event_sources) do
      add :gap_since, :utc_datetime_usec
      add :gap_until, :utc_datetime_usec
    end
  end
end
