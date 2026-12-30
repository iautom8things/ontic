defmodule Ontic.Repo.Migrations.LetEventSubscriptionsChange do
  @moduledoc """
  A subscription to events can be silent for a while and can end at a time (ontic.events.update).
  """
  use Ecto.Migration

  def change do
    alter table(:event_subscriptions) do
      add :muted_until, :utc_datetime_usec
      add :expires_at, :utc_datetime_usec
    end
  end
end
