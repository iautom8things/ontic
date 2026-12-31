defmodule Ontic.Repo.Sqlite.Migrations.CountTheDaysOfASentryWatch do
  # The twin of the Postgres migration with this version (ontic.sentry.days).
  use Ecto.Migration

  @added [
    {"sentry_project_links", "days", "JSON_TEXT NOT NULL DEFAULT '{}'"},
    {"sentry_project_links", "active_at", "TEXT"},
    {"sentry_project_links", "away_since", "TEXT"},
    {"sentry_asks", "about", "JSON_TEXT NOT NULL DEFAULT '{}'"},
    {"event_sources", "days", "JSON_TEXT NOT NULL DEFAULT '{}'"}
  ]

  def up do
    for {table, column, type} <- @added,
        do: execute(~s(ALTER TABLE "#{table}" ADD COLUMN "#{column}" #{type}))
  end

  def down do
    for {table, column, _type} <- Enum.reverse(@added),
        do: execute(~s(ALTER TABLE "#{table}" DROP COLUMN "#{column}"))
  end
end
