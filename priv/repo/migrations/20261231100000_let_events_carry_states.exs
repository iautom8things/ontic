defmodule Ontic.Repo.Migrations.LetEventsCarryStates do
  @moduledoc """
  States of a watched Sentry project (ontic.events.states). A source counts the states it gave
  out, knows whose login it was bound to and which machine holds each project. A wish for states
  carries the numbers of the watch it belongs to.
  """
  use Ecto.Migration

  def change do
    alter table(:event_sources) do
      add :obs, :bigint, null: false, default: 0
      add :principal_id, :text
      add :places, :map, null: false, default: %{}
    end

    alter table(:event_wishes) do
      add :home_gen, :bigint
      add :wish_gen, :bigint
    end
  end
end
