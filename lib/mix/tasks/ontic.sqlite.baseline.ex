defmodule Mix.Tasks.Ontic.Sqlite.Baseline do
  @shortdoc "Writes the SQLite schema from the Postgres migrations"
  @moduledoc """
  Writes priv/sqlite/baseline.sql, the tables, indexes and starting rows the
  first SQLite migration loads, from what the Postgres migrations make. It runs
  them in a scratch database of its own and drops it, so it never reads another
  one. The file holds no triggers: Ontic.Ledger.Triggers makes those.

      mix ontic.sqlite.baseline [--check]

  Run it after adding a Postgres migration. `--check` writes nothing and fails when
  the file is stale. A test does the same.

  The search indexes are left out, since SQLite searches another way, and Oban's
  tables come from Oban's own SQLite migration. Random ids become fixed ones and
  times are read as the file loads, so the same migrations give the same file.
  A `varchar(n)` becomes text with a check on its length. The owner's old tag is a
  placeholder that the first migration fills in (`Ontic.Compat.LegacyOwner`).

  Once a machine has real data on SQLite, the file must not change. Mark it with
  the line `-- frozen` at its top. From then on a schema change is two migrations
  with one version, in priv/repo/migrations and priv/sqlite/migrations, and
  `--check` fails when one of them is missing. It also fails for a migration that
  merges later with a version older than the file's, which the file lists.
  """
  use Mix.Task

  alias Ecto.Adapters.Postgres
  alias Ontic.Compat.LegacyOwner
  alias Ontic.Ledger.Triggers
  alias Ontic.Repo

  @file_path "priv/sqlite/baseline.sql"
  @postgres "priv/repo/migrations"
  @sqlite "priv/sqlite/migrations"
  @between ";\n\n"
  @not_ours ~w(oban_jobs oban_peers schema_migrations)
  @random_ids ~w(changes change_rows look_versions)

  # Postgres holds these as one JSON value, but their Ecto fields are lists of maps.
  @lists [["look_versions", "diff"], ["look_preset_revisions", "diff"]]

  @types %{
    "bool" => "BOOL",
    "bytea" => "BLOB",
    "date" => "TEXT",
    "int4" => "INTEGER",
    "int8" => "INTEGER",
    "float8" => "REAL",
    "text" => "TEXT",
    "varchar" => "TEXT",
    "uuid" => "TEXT",
    "timestamp" => "TEXT",
    "jsonb" => "JSON_TEXT",
    "_text" => "JSON_TEXT",
    "_uuid" => "JSON_TEXT",
    "_jsonb" => "JSON_TEXT_LIST"
  }

  @impl Mix.Task
  def run(args) do
    {opts, [], []} = OptionParser.parse(args, strict: [check: :boolean])
    Mix.Task.run("app.config")
    {:ok, _} = Application.ensure_all_started([:postgrex, :ecto_sql])

    if opts[:check] do
      with {:error, why} <- check(), do: Mix.raise(why)
      Mix.shell().info("#{@file_path} matches the Postgres migrations")
    else
      if frozen?(read()),
        do: Mix.raise("#{@file_path} is frozen. Write a migration in #{@sqlite}.")

      write!(generate())
      Mix.shell().info("Wrote #{@file_path}")
    end
  end

  @doc "Whether the baseline still says what the Postgres migrations make."
  @spec check(String.t() | nil) :: :ok | {:error, String.t()}
  def check(generated \\ nil) do
    current = read()

    cond do
      frozen?(current) ->
        twins(versions(@postgres), versions(@sqlite), covered(current))

      current == (generated || generate()) and
          versions(@sqlite) == [Enum.max(versions(@postgres))] ->
        :ok

      true ->
        {:error, "#{@file_path} is stale. Run mix ontic.sqlite.baseline and commit the result."}
    end
  end

  @doc """
  Whether each migration after the frozen baseline is there in both forms, and
  each older one is among those the baseline covers.
  """
  @spec twins([integer()], [integer()], [integer()]) :: :ok | {:error, String.t()}
  def twins(postgres, [baseline | sqlite], covered) do
    {older, later} = Enum.split_with(postgres, &(&1 <= baseline))

    case {older -- covered, later -- sqlite, sqlite -- later} do
      {[], [], []} ->
        :ok

      {[_ | _] = late, _, _} ->
        {:error,
         "The frozen baseline misses these migrations. Give each a version after " <>
           "#{baseline} and a twin: #{Enum.map_join(late, ", ", &"#{@postgres}/#{&1}")}"}

      {[], no_sqlite, no_postgres} ->
        missing =
          for(v <- no_sqlite, do: "#{@sqlite}/#{v}") ++
            for v <- no_postgres, do: "#{@postgres}/#{v}"

        {:error, "These migrations have no twin: #{Enum.join(missing, ", ")}"}
    end
  end

  @doc "The statements of a baseline, in order."
  @spec statements(String.t()) :: [String.t()]
  def statements(sql), do: sql |> LegacyOwner.show_old() |> String.split(@between, trim: true)

  @doc "The Postgres migrations a baseline says it covers."
  @spec covered(String.t()) :: [integer()]
  def covered(sql) do
    case Regex.run(~r/^-- Covers: (.*)$/m, sql) do
      [_, versions] -> versions |> String.split() |> Enum.map(&String.to_integer/1)
      nil -> []
    end
  end

  defp frozen?(sql), do: String.starts_with?(sql, "-- frozen\n")
  defp read, do: if(File.exists?(@file_path), do: File.read!(@file_path), else: "")

  defp versions(dir) do
    for path <- Path.wildcard(dir <> "/*_*.exs") do
      {version, _} = path |> Path.basename() |> Integer.parse()
      version
    end
    |> Enum.sort()
  end

  defp write!(sql) do
    File.write!(@file_path, sql)
    [old] = Path.wildcard(@sqlite <> "/*_load_baseline.exs")
    File.rename!(old, "#{@sqlite}/#{Enum.max(versions(@postgres))}_load_baseline.exs")
  end

  @doc "The baseline the Postgres migrations make now."
  @spec generate() :: String.t()
  def generate do
    config =
      Repo.config()
      |> Keyword.drop([:name])
      |> Keyword.merge(
        database: "#{Repo.config()[:database]}_baseline_#{System.pid()}",
        pool: DBConnection.ConnectionPool,
        pool_size: 2,
        log: false
      )

    :ok = Postgres.storage_up(config)

    try do
      {:ok, pid} = Repo.start_link([name: nil] ++ config)
      previous = Repo.put_dynamic_repo(pid)

      try do
        Ecto.Migrator.run(Repo, @postgres, :up, all: true, dynamic_repo: pid, log: false)
        LegacyOwner.hide_old(render())
      after
        Repo.put_dynamic_repo(previous)
        Supervisor.stop(pid)
      end
    after
      Postgres.storage_down(config)
    end
  end

  defp render do
    tables = tables()

    sections = [
      schema: Enum.map(tables, &create_table/1) ++ indexes(),
      rows: starting_rows(tables)
    ]

    for {_, statements} <- sections, sql <- statements, String.contains?(sql, @between) do
      Mix.raise("a statement holds the text that ends one: #{sql}")
    end

    """
    -- Written by mix ontic.sqlite.baseline from the Postgres migrations. Do not edit.
    -- Covers: #{Enum.join(versions(@postgres), " ")}
    -- Tables and indexes.
    #{Enum.map_join(sections[:schema], @between, & &1)};

    -- The one row holds the change a transaction is writing, for the triggers.
    CREATE TABLE "current_change" (
      "one" INTEGER PRIMARY KEY CHECK ("one" = 1),
      "change_id" TEXT,
      "fact_sync" TEXT
    );

    -- Starting rows.
    INSERT INTO "current_change" ("one") VALUES (1);

    #{Enum.map_join(sections[:rows], @between, & &1)};
    """
  end

  defp rows(sql), do: Repo.query!(sql, [], log: false).rows

  defp tables do
    columns =
      rows("""
      SELECT table_name, column_name, udt_name, character_maximum_length,
             is_nullable = 'YES', column_default, generation_expression
      FROM information_schema.columns
      WHERE table_schema = 'public' ORDER BY table_name, ordinal_position
      """)

    constraints =
      rows("""
      SELECT conrelid::regclass::text, conname, pg_get_constraintdef(oid)
      FROM pg_constraint
      WHERE connamespace = 'public'::regnamespace AND contype <> 't' AND conrelid <> 0
      ORDER BY 1, contype <> 'p', contype, conname
      """)

    columns =
      for [table, column, type | rest] <- columns,
          do: [table, column, if([table, column] in @lists, do: "_jsonb", else: type) | rest]

    for {name, columns} <- columns |> Enum.group_by(&hd/1, &tl/1) |> Enum.sort(),
        name not in @not_ours do
      constraints =
        for [^name, constraint, definition] <- constraints, do: {constraint, definition}

      {name, columns, constraints}
    end
  end

  defp create_table({name, columns, constraints}) do
    lines =
      Enum.map(columns, &column(name, &1)) ++
        for {constraint, definition} <- constraints,
            do:
              ~s(CONSTRAINT "#{constraint}" #{definition |> String.replace(" NOT VALID", "") |> sql()})

    ~s|CREATE TABLE "#{name}" (\n  #{Enum.join(lines, ",\n  ")}\n)|
  end

  defp column(table, [name, type, limit, null?, default, generated]) do
    ~s("#{name}" #{Map.fetch!(@types, type)}) <>
      if(null?, do: "", else: " NOT NULL") <>
      if(default, do: " DEFAULT " <> default(default), else: "") <>
      if(generated, do: " GENERATED ALWAYS AS (#{sql(generated)}) STORED", else: "") <>
      if(limit,
        do: ~s| CONSTRAINT "#{table}_#{name}_limit" CHECK (length("#{name}") <= #{limit})|,
        else: ""
      )
  end

  defp default("gen_random_uuid()"), do: "(#{Triggers.uuid_sql()})"
  defp default("ARRAY[]::" <> _), do: "'[]'"
  defp default("true"), do: "1"
  defp default("false"), do: "0"

  defp default(default) do
    if default =~ "clock_timestamp()" or default =~ "now()",
      do: "(#{Triggers.now_sql()})",
      else: sql(default)
  end

  defp indexes do
    for [table, name, definition] <-
          rows("""
          SELECT tablename, indexname, indexdef FROM pg_indexes
          WHERE schemaname = 'public' AND indexname NOT IN (SELECT conname FROM pg_constraint)
          ORDER BY tablename, indexname
          """),
        table not in @not_ours,
        not String.contains?(definition, " USING gin "),
        do: index(name, definition)
  end

  # SQLite has no NULLS NOT DISTINCT, and an index there needs a column.
  defp index("accounts_system_workspace_external_id_index", definition) do
    definition
    |> String.replace(" NULLS NOT DISTINCT", "")
    |> String.replace("workspace,", "COALESCE(workspace, ''),")
    |> index_sql()
  end

  defp index("users_single_owner_index", definition),
    do: definition |> String.replace("((true))", "((id IS NOT NULL))") |> index_sql()

  defp index(_name, definition), do: index_sql(definition)

  defp index_sql(definition) do
    definition
    |> String.replace([" USING btree", "public.", " NULLS LAST"], "")
    |> sql()
  end

  # Postgres prints an expression one way, so these cover what the migrations use.
  # Anything left over stops the task.
  defp sql(expression) do
    sql =
      expression
      |> String.replace(~r/::(character varying|[a-z]+)(\[\])?/, "")
      |> String.replace(~r/= ANY \(\(ARRAY\[([^\]]*)\]\)\)/, "IN (\\1)")
      |> String.replace(~r/= ANY \(ARRAY\[([^\]]*)\]\)/, "IN (\\1)")
      |> String.replace(~r/<> ALL \(ARRAY\[([^\]]*)\]\)/, "NOT IN (\\1)")
      |> String.replace(~r/num_nonnulls\(([^)]*)\)/, &nonnulls/1)
      |> String.replace(~r/md5\(\('ontic\.domain\.' \|\| (\w+)\)\)/, &domain_id/1)
      |> String.replace("slug ~ '^[a-z0-9][a-z0-9-]{0,39}$'", """
      length(slug) <= 40 AND slug GLOB '[a-z0-9]*' AND slug NOT GLOB '*[^a-z0-9-]*'\
      """)
      |> String.replace(["char_length", "octet_length"], "length")
      |> String.replace("jsonb_typeof", "json_type")
      |> String.replace(~r/(?<![\w"'])set(?=[ ,)])/, ~s("set"))

    if sql =~ ~r/::|~|\b(ANY|ALL|ARRAY|DISTINCT|NULLS|md5)\b/,
      do: Mix.raise("no SQLite form for: #{expression}")

    sql
  end

  defp nonnulls(call) do
    [_, columns] = Regex.run(~r/\((.*)\)/, call)
    "(" <> Enum.map_join(String.split(columns, ", "), " + ", &"(#{&1} IS NOT NULL)") <> ")"
  end

  # SQLite has no md5, and a check allows only these two names.
  defp domain_id(call) do
    [_, column] = Regex.run(~r/\|\| (\w+)/, call)

    ids =
      for name <- ~w(personal work),
          do: " WHEN '#{name}' THEN '#{fixed_id("ontic.domain." <> name)}'"

    "CASE #{column}#{ids} END"
  end

  defp fixed_id(name), do: :md5 |> :crypto.hash(name) |> Ecto.UUID.load!()

  # Changes come first, so their times come before those of their rows.
  defp starting_rows(tables) do
    rows =
      for {name, columns, _} <- Enum.sort_by(tables, &(elem(&1, 0) != "changes")),
          [row] <- rows("SELECT to_jsonb(t) FROM \"#{name}\" t ORDER BY #{order(name)}"),
          do: {name, columns, row}

    ids =
      for {name, group} <- Enum.group_by(rows, &elem(&1, 0), &elem(&1, 2)),
          name in @random_ids,
          {row, n} <- Enum.with_index(group, 1),
          into: %{},
          do: {row["id"], fixed_id("ontic.baseline.#{name}.#{n}")}

    length(rows) < 1000 || Mix.raise("more starting rows than one millisecond holds")

    for {{name, columns, row}, n} <- Enum.with_index(rows, 1) do
      written =
        for [column, type, _, _, _, nil] <- columns, do: {column, value(row[column], type, n)}

      names = Enum.map_join(written, ", ", &~s("#{elem(&1, 0)}"))

      sql =
        ~s|INSERT INTO "#{name}" (#{names}) VALUES (#{Enum.map_join(written, ", ", &elem(&1, 1))})|

      String.replace(sql, Map.keys(ids), &Map.fetch!(ids, &1))
    end
  end

  # In byte order, since servers differ in how they sort text.
  defp order("changes"), do: "t.at"

  defp order("change_rows"),
    do: """
    (SELECT at FROM changes WHERE id = t.change_id),
    t.table_name COLLATE "C", t.row_id COLLATE "C", t.at
    """

  defp order(_table), do: ~s|to_jsonb(t)::text COLLATE "C"|

  defp value(nil, _type, _n), do: "NULL"
  defp value(true, "bool", _n), do: "1"
  defp value(false, "bool", _n), do: "0"
  defp value(number, _type, _n) when is_number(number), do: to_string(number)

  # Read as the file loads. The row's number is its microseconds, so rows keep
  # their order when one millisecond takes many.
  defp value(_time, "timestamp", n) do
    "strftime('%Y-%m-%dT%H:%M:%f', 'now') || '#{String.pad_leading("#{n}", 3, "0")}Z'"
  end

  # Ecto stores each map of a list as a string of JSON.
  defp value(list, "_jsonb", _n),
    do: list |> Enum.map(&Jason.encode!/1) |> Jason.encode!() |> quoted()

  defp value(json, "jsonb", _n), do: json |> Jason.encode!() |> quoted()
  defp value(list, "_" <> _, _n), do: list |> Jason.encode!() |> quoted()
  defp value(text, _type, _n) when is_binary(text), do: quoted(text)

  defp quoted(text), do: "'" <> String.replace(text, "'", "''") <> "'"
end
