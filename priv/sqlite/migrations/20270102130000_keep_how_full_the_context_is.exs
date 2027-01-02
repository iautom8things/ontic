defmodule Ontic.Repo.Sqlite.Migrations.KeepHowFullTheContextIs do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  @columns [
    {"fill", "JSON_TEXT"},
    {"compactions", "JSON_TEXT_LIST"},
    {"compactions_total", "INTEGER"},
    {"compactions_backfilled_at", "TEXT"}
  ]

  def up do
    for {column, type} <- @columns,
        do: execute(~s(ALTER TABLE "sessions" ADD COLUMN "#{column}" #{type}))
  end

  def down do
    for {column, _type} <- @columns,
        do: execute(~s(ALTER TABLE "sessions" DROP COLUMN "#{column}"))
  end
end
