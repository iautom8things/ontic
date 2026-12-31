defmodule Ontic.Repo.Migrations.LetEventSubscriptionsCross do
  @moduledoc """
  The owner may point a work login at a personal place (ontic.events.crossing).
  """
  use Ecto.Migration

  def change do
    alter table(:event_subscriptions) do
      add :crossing, :boolean, null: false, default: false
    end
  end
end
