defmodule Ontic.Search.Index do
  @moduledoc """
  The full text tables of a SQLite build, in place of the search indexes a
  Postgres build gets from its migrations. `Ontic.Search.Sqlite` reads them.

  A table under search has `search_<table>_words`, whole words of any letter
  case, and most have `search_<table>_grams`, the trigrams of
  `Ontic.Search.Trigram` for near spellings and parts of words. Both hold only
  the index, never the text, and point at a row by its rowid. SQLite keeps those
  in a `VACUUM` of a table with an index of its own, which each table here has.

  Triggers keep them equal to the table, so a rollback, a cascade and an undo
  need nothing more. To put a table under search, add it to `@tables`. Each
  column is SQL over the row, which `@` stands for, and `:from` lists the
  columns it reads.
  """

  # The last folder of a path.
  folder = fn column ->
    path = "rtrim(#{column}, '/')"
    "substr(#{path}, length(rtrim(#{path}, replace(#{path}, '/', ''))) + 1)"
  end

  project =
    "concat_ws(' ', @.name, @.slug, @.repo_key, #{folder.("@.workdir")}, @.description)"

  aliases = "(SELECT group_concat(value, ' ') FROM json_each(@.alias_keys))"

  @tables %{
    "agents" => [
      from: ~w(name slug),
      words: [label: "concat_ws(' ', @.name, @.slug)"],
      grams: [label: "concat_ws(' ', @.name, @.slug)"]
    ],
    "projects" => [
      from: ~w(name slug repo_key workdir description),
      words: [label: project],
      grams: [label: project]
    ],
    "threads" => [
      from: ~w(title worktree_branch description),
      words: [label: "concat_ws(' ', @.title, @.worktree_branch)", description: "@.description"],
      grams: [label: "concat_ws(' ', @.title, @.worktree_branch)"]
    ],
    "workers" => [
      from: ~w(title ticket_ref worktree),
      words: [label: "concat_ws(' ', @.title, @.ticket_ref, #{folder.("@.worktree")})"],
      grams: [label: "concat_ws(' ', @.title, @.ticket_ref, #{folder.("@.worktree")})"]
    ],
    "nodes" => [
      from: ~w(name name_key alias_keys),
      words: [label: "concat_ws(' ', @.name, #{aliases})"],
      grams: [name_key: "@.name_key", aliases: aliases]
    ],
    "facts" => [
      from: ~w(value_text),
      words: [value_text: "@.value_text"],
      grams: [value_text: "@.value_text"]
    ],
    "fact_sources" => [from: ~w(excerpt), words: [excerpt: "@.excerpt"]]
  }

  # Characters outside ASCII that end a word: marks, punctuation and symbols.
  # Each range holds no letter and no digit. The marks of scripts such as Hindi
  # and Arabic are not here, so a near spelling in those can be missed. Whole
  # words and parts of words are found.
  @breaks [
    0x80..0xA9,
    0xAB..0xB1,
    0xB4..0xB4,
    0xB6..0xB8,
    0xBB..0xBB,
    0xBF..0xBF,
    0xD7..0xD7,
    0xF7..0xF7,
    0x300..0x36F,
    0x2000..0x206F,
    0x20A0..0x20FF,
    0x2190..0x245F,
    0x2500..0x2775,
    0x2794..0x2BFF,
    0x3000..0x3004,
    0x3008..0x3020,
    0xFE00..0xFE0F,
    0xFF01..0xFF0F,
    0x1F000..0x1F0FF,
    0x1F300..0x1FAFF
  ]
  # The space comes first, since each of the others turns into two.
  @ascii_breaks [32..47, 9..13, 58..64, 91..96, 123..126]
  # The breaks prose has most, replaced without the slow path.
  @common ~w(— – ‘ ’ “ ” … · • → ×)

  @break_class Enum.map_join(@breaks, fn first..last//_ -> <<first::utf8, ?-, last::utf8>> end)
  @break Regex.compile!("[\\x00-\\x2F\\x3A-\\x40\\x5B-\\x60\\x7B-\\x7F#{@break_class}]", "u")

  @doc "The tables under search with their options."
  @spec tables() :: %{String.t() => keyword()}
  def tables, do: @tables

  @doc "SQL for a column of `table`'s trigram table, over the row `row`."
  @spec text(String.t(), atom(), String.t()) :: String.t()
  def text(table, column, row), do: String.replace(@tables[table][:grams][column], "@", row)

  @doc "The code points outside ASCII that end a word."
  @spec breaks() :: [Range.t()]
  def breaks, do: @breaks

  @doc """
  Makes what is missing or out of date, and fills it from its table. A table
  whose triggers are gone, as after a migration that built it again, is filled
  again too, since rows may have changed without them. Reads the schema and
  writes nothing when all is as it should be.
  """
  @spec refresh!(Ecto.Repo.t()) :: :ok
  def refresh!(repo) do
    present = present(repo)
    wanted = Map.new(@tables, fn {table, opts} -> {table, objects(table, opts)} end)
    known = for {_table, objects} <- wanted, {name, _sql} <- objects, do: name

    for {name, _sql} <- present, name not in known, do: drop!(repo, name)

    for {table, objects} <- wanted, Map.take(present, Map.keys(objects)) != objects do
      for {name, _sql} <- objects, is_map_key(present, name), do: drop!(repo, name)
      # A full text table comes before the triggers that write to it.
      for {_name, sql} <- Enum.sort_by(objects, &elem(&1, 1), :desc), do: write!(repo, sql)
      for {kind, columns} <- kinds(@tables[table]), do: fill!(repo, table, kind, columns)
    end

    :ok
  end

  defp present(repo) do
    sql = """
    SELECT name, sql FROM sqlite_master
    WHERE name GLOB 'search_*' AND (type = 'trigger' OR sql LIKE 'CREATE VIRTUAL TABLE%')
    """

    Map.new(repo.query!(sql, [], log: false).rows, &List.to_tuple/1)
  end

  defp drop!(repo, name) do
    kind = if String.ends_with?(name, ["_words", "_grams"]), do: "TABLE", else: "TRIGGER"
    write!(repo, ~s(DROP #{kind} "#{name}"))
  end

  defp write!(repo, sql), do: repo.query!(sql, [], write: true, log: false)

  defp kinds(opts), do: Keyword.take(opts, [:words, :grams])

  defp objects(table, opts) do
    tables =
      for {kind, columns} <- kinds(opts),
          do: {"search_#{table}_#{kind}", create(table, kind, columns)}

    delete =
      for {kind, _} <- kinds(opts),
          do: "DELETE FROM search_#{table}_#{kind} WHERE rowid = OLD.rowid;"

    insert =
      for {kind, columns} <- kinds(opts), do: insert(table, kind, columns, "NEW", "") <> ";"

    triggers =
      for {name, on, body} <- [
            {"insert", "INSERT", insert},
            {"update", "UPDATE OF #{Enum.join(opts[:from], ", ")}", delete ++ insert},
            {"delete", "DELETE", delete}
          ] do
        name = "search_#{table}_#{name}"

        {name,
         "CREATE TRIGGER #{name} AFTER #{on} ON #{table}\nBEGIN\n#{Enum.join(body, "\n")}\nEND"}
      end

    Map.new(tables ++ triggers)
  end

  # Without its own copy of the text, a table can still drop a row by its rowid.
  defp create(table, kind, columns) do
    options =
      case kind do
        :words -> "tokenize = 'unicode61 remove_diacritics 0'"
        :grams -> "tokenize = 'trigram'"
      end

    "CREATE VIRTUAL TABLE search_#{table}_#{kind} USING fts5(#{Enum.join(Keyword.keys(columns), ", ")}, " <>
      "content = '', contentless_delete = 1, #{options})"
  end

  defp fill!(repo, table, kind, columns) do
    write!(repo, insert(table, kind, columns, "t", " FROM #{table} t"))
    name = "search_#{table}_#{kind}"
    write!(repo, "INSERT INTO #{name}(#{name}) VALUES ('optimize')")
  end

  defp insert(table, kind, columns, row, from) do
    values =
      for {_name, sql} <- columns do
        sql = String.replace(sql, "@", row)
        if kind == :grams, do: spread_sql(sql), else: sql
      end

    "INSERT INTO search_#{table}_#{kind}(rowid, #{Enum.join(Keyword.keys(columns), ", ")}) " <>
      "SELECT #{Enum.join(["#{row}.rowid" | values], ", ")}#{from}"
  end

  @doc """
  `text` with two spaces for each break, so the trigrams SQLite reads in it are
  those of `Ontic.Search.Trigram`, and some more that hold two or three spaces in
  other places.
  """
  @spec spread(String.t()) :: String.t()
  def spread(text), do: "  " <> Regex.replace(@break, text, "  ") <> " "

  @doc "SQL for `spread/1` of the text `sql` gives."
  @spec spread_sql(String.t()) :: String.t()
  def spread_sql(sql) do
    codes = Enum.concat(@ascii_breaks) ++ Enum.map(@common, fn <<code::utf8>> -> code end)
    replaced = Enum.reduce(codes, sql, &"replace(#{&2}, char(#{&1}), '  ')")

    """
    '  ' || (SELECT CASE
      WHEN octet_length(text) = length(text) OR text NOT GLOB '*[#{@break_class}]*' THEN text
      ELSE #{by_character("text")} END
    FROM (SELECT #{replaced} AS text)) || ' '\
    """
  end

  # SQLite has no regular expressions, so this looks at each character. Finding
  # one counts from the start of its text, so this cuts the text in blocks and
  # those in parts. A part that is not materialized is cut again for each letter.
  defp by_character(text) do
    """
    (WITH RECURSIVE
      blocks(start, block) AS (SELECT 0, substr(#{text}, 1, 10000) UNION ALL
        SELECT start + 10000, substr(#{text}, start + 10001, 10000) FROM blocks WHERE length(block) = 10000),
      places(place) AS (SELECT 0 UNION ALL SELECT place + 1 FROM places WHERE place < 99),
      parts(start, part) AS MATERIALIZED (SELECT start + place * 100, substr(block, place * 100 + 1, 100)
        FROM blocks CROSS JOIN places WHERE place * 100 < length(block)),
      letters(at, letter) AS (SELECT start + place, substr(part, place + 1, 1)
        FROM parts CROSS JOIN places WHERE place < length(part))
    SELECT group_concat(CASE WHEN letter GLOB '[#{@break_class}]' THEN '  ' ELSE letter END, '' ORDER BY at)
    FROM letters)\
    """
  end
end
