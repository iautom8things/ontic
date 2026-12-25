defmodule Ontic.Repo.Sqlite.Migrations.LoadBaseline do
  # The schema the Postgres migrations up to this version make, written by
  # mix ontic.sqlite.baseline, which renames this file.
  use Ecto.Migration

  alias Ontic.Compat.LegacyOwner

  @between ";\n\n"

  def up do
    Oban.Migration.up(version: 1)
    execute(&load/0)
  end

  defp load do
    sql = "../baseline.sql" |> Path.expand(__DIR__) |> File.read!() |> LegacyOwner.show_old()
    for statement <- String.split(sql, @between), do: repo().query!(statement, [], log: false)
  end
end
