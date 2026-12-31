defmodule Ontic.Repo.Migrations.CountTheDaysOfASentryWatch do
  @moduledoc """
  What a watch of a Sentry project counted each day, and the requests of its login
  (ontic.sentry.days). `active_at` is when it began to ask, `away_since` the last time before a
  break that the next question names, and `about` what a question says beside its incidents.
  """
  use Ecto.Migration

  def change do
    alter table(:sentry_project_links) do
      add :days, :map, null: false, default: %{}
      add :active_at, :utc_datetime_usec
      add :away_since, :utc_datetime_usec
    end

    alter table(:sentry_asks) do
      add :about, :map, null: false, default: %{}
    end

    alter table(:event_sources) do
      add :days, :map, null: false, default: %{}
    end
  end
end
