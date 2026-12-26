defmodule Ontic.SqliteSchema do
  @moduledoc """
  What a SQLite file's schema holds, in a form two files can be compared by. A
  column added later sits last and a table built again has other text, so columns,
  keys and checks compare by what they say and not by their order.
  """

  @doc "Each table's columns, foreign keys and checks, and the indexes by name."
  def read(repo) do
    tables =
      for [name, sql] <-
            rows(
              repo,
              "SELECT name, sql FROM sqlite_master WHERE type = 'table' AND sql IS NOT NULL AND name NOT GLOB 'search_*' AND name NOT GLOB 'sqlite_stat*'"
            ),
          name != "schema_migrations",
          into: %{},
          do: {name, table(repo, name, sql)}

    indexes =
      for [name, sql] <- rows(repo, "SELECT name, sql FROM sqlite_master WHERE type = 'index'"),
          sql != nil,
          into: %{},
          do: {name, plain(sql)}

    %{tables: tables, indexes: indexes}
  end

  @doc "Each path where two schemas differ, with what each side holds there."
  def diff(same, same), do: []

  def diff(%{} = left, %{} = right) do
    for key <- Enum.uniq(Map.keys(left) ++ Map.keys(right)),
        {path, a, b} <- diff(left[key], right[key]),
        do: {[key | path], a, b}
  end

  def diff(left, right) when is_list(left) and is_list(right),
    do: [{[], left -- right, right -- left}]

  def diff(left, right), do: [{[], left, right}]

  defp table(repo, name, sql) do
    columns =
      for [column, type, not_null, default, key, hidden] <-
            rows(
              repo,
              ~s|SELECT name, type, "notnull", dflt_value, pk, hidden FROM pragma_table_xinfo('#{name}')|
            ),
          into: %{},
          do: {column, {type, not_null, default, key, hidden}}

    keys =
      repo
      |> rows(
        ~s|SELECT id, "table", "from", "to", on_update, on_delete FROM pragma_foreign_key_list('#{name}') ORDER BY id, seq|
      )
      |> Enum.group_by(&hd/1, &tl/1)
      |> Map.values()
      |> Enum.sort()

    # A column's own check or generated value has no pragma, so read its line.
    checks = for part <- parts(sql), part =~ ~r/\bCHECK\b|\bGENERATED\b/, do: plain(part)

    %{
      columns: columns,
      keys: keys,
      checks: Enum.sort(checks),
      deferred: sql =~ "INITIALLY DEFERRED"
    }
  end

  defp rows(repo, sql), do: repo.query!(sql).rows

  defp plain(sql) do
    sql |> String.replace("\"", "") |> String.replace(~r/\s+/, " ") |> String.trim()
  end

  # The comma-separated parts between a CREATE TABLE's outer parentheses.
  defp parts(sql) do
    [_, body] = String.split(sql, "(", parts: 2)
    split(String.graphemes(body), 0, false, "", [])
  end

  defp split(["'" | rest], depth, text?, part, parts),
    do: split(rest, depth, not text?, part <> "'", parts)

  defp split([char | rest], depth, true, part, parts),
    do: split(rest, depth, true, part <> char, parts)

  defp split([")" | _], 0, false, part, parts), do: [part | parts]
  defp split(["," | rest], 0, false, part, parts), do: split(rest, 0, false, "", [part | parts])

  defp split(["(" | rest], n, false, part, parts),
    do: split(rest, n + 1, false, part <> "(", parts)

  defp split([")" | rest], n, false, part, parts),
    do: split(rest, n - 1, false, part <> ")", parts)

  defp split([char | rest], n, false, part, parts), do: split(rest, n, false, part <> char, parts)
end
