defmodule Ontic.Repo.ImportPostgres do
  @moduledoc """
  Copies a Postgres database of Ontic's into a new SQLite file, with Ontic
  stopped. `Ontic.Release.import_postgres/2` runs it.

  It reads Postgres in one read-only snapshot. The file has mode 600 and a name
  of its own until every check has passed, and a failure removes it. The order
  matters, since a trigger would refuse audited rows, write false history, and
  drop a watch message that loads before its session:

    1. Make the tables with the SQLite migrations, and no triggers.
    2. Empty them, since Postgres holds the starting rows as they are now.
    3. Copy every row.
    4. Make the triggers, fill the search tables, and count the rows for SQLite's planner.
    5. Compare each row with Postgres, then check the foreign keys and the file.

  The columns come from both databases. A table or a column on one side only, or
  a type with no SQLite form here, stops the import by name.

  Two values change on the way. A running job becomes available, one attempt
  lower, as the reconcilers do at boot. A time in `change_rows.old` gets the
  format of the time columns, since Postgres writes it another way there and
  SQLite compares times as text.

  The SQLite schema starts a little after 0.1.6, the last release on Postgres
  that everyone could get. A database from there on gets the few columns made
  since with their defaults, and the owner's old tag is renamed once the rows
  are compared, as the Postgres migrations in between do.

  SQLite holds every row to every check, also to one Postgres never ran on its
  old rows (`NOT VALID`). The import names each row that breaks one and stops.
  """

  alias Ecto.Adapters.SQL
  alias Ontic.Compat.LegacyOwner
  alias Ontic.Ledger.Triggers
  alias Ontic.Repo.{Pool, Snapshot}

  # Who leads Oban's cluster now, and the change a transaction is writing.
  @only_postgres ["oban_peers", "schema_migrations"]
  @only_sqlite ["current_change", "schema_migrations"]

  # The schema of 0.1.6, and what the Postgres migrations add between it and the
  # first SQLite one. Each column is null or has a default.
  @oldest 20_261_218_181_830
  @added [
    {"fact_candidates", "sent_by_agent"},
    {"agents", "settled_at"},
    {"agents", "snoozed_until"}
  ]

  # Where 20261221200000 renames the owner's old tag, and on which rows.
  @owner_tags [
    {"changes", "actor_id", "owner", "actor_kind IN ('owner', '#{LegacyOwner.old("owner")}')"},
    {"changes", "actor_kind", "owner", "true"},
    {"turns", "by", "owner", "true"},
    {"turns", "stop_reason", "ended_by_owner", "true"},
    {"session_inbox", "by", "owner", "true"},
    {"sessions", "end_reason", "ended_by_owner", "true"},
    {"watches", "end_reason", "ended_by_owner", "true"},
    {"eval_answers", "graded_by", "owner", "true"},
    {"eval_runs", "failure_reason", "ended_by_owner", "true"},
    {"look_versions", "who", "owner", "true"},
    {"look_preset_revisions", "who", "owner", "true"}
  ]

  # The rows held in memory at once.
  @chunk 50

  @postgres_columns """
  SELECT c.relname, a.attname, CASE t.typtype WHEN 'e' THEN 'text' ELSE t.typname END,
         a.attgenerated <> '', array_position(i.indkey::int2[], a.attnum)
  FROM pg_class c
  JOIN pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
  JOIN pg_type t ON t.oid = a.atttypid
  LEFT JOIN pg_index i ON i.indrelid = c.oid AND i.indisprimary
  WHERE c.relnamespace = 'public'::regnamespace AND c.relkind IN ('r', 'p')
  ORDER BY c.relname, a.attnum
  """

  @sqlite_columns """
  SELECT m.name, x.name, x.type, x.hidden
  FROM sqlite_master m, pragma_table_xinfo(m.name) x
  WHERE m.type = 'table' AND m.name NOT GLOB 'sqlite_*'
  """

  @not_valid """
  SELECT c.relname, k.conname, pg_get_expr(k.conbin, k.conrelid)
  FROM pg_constraint k JOIN pg_class c ON c.oid = k.conrelid
  WHERE k.contype = 'c' AND NOT k.convalidated AND c.relnamespace = 'public'::regnamespace
  """

  @last_ids """
  SELECT c.relname, pg_sequence_last_value(s.oid)
  FROM pg_class s
  JOIN pg_depend d ON d.objid = s.oid AND d.classid = 'pg_class'::regclass AND d.deptype IN ('a', 'i')
  JOIN pg_class c ON c.oid = d.refobjid
  WHERE s.relkind = 'S' AND s.relnamespace = 'public'::regnamespace
  """

  @doc """
  Imports the database the Postgrex options `source` name into a new file at
  `target`, through `repo`, a SQLite repo that is not running. Gives the number
  of rows of each table. With `check: true` it does all but keep the file.
  """
  @spec run!(Ecto.Repo.t(), keyword(), Path.t(), keyword()) :: %{String.t() => non_neg_integer()}
  def run!(repo, source, target, opts \\ []) do
    source = source!(source)
    partial = Snapshot.partial(target)
    free!(target)

    {:ok, _} = Application.ensure_all_started([:postgrex, :ecto_sql])
    {:ok, _} = repo.__adapter__().ensure_all_started(repo.config(), :temporary)
    {:ok, postgres} = Postgrex.start_link(source)

    try do
      File.mkdir_p!(Path.dirname(target))

      with {:error, reason} <- Snapshot.create(partial),
           do: raise("could not make #{partial}: #{:file.format_error(reason)}")

      counts = with_file(repo, partial, fn -> snapshot!(postgres, repo) end)
      unless opts[:check], do: publish!(partial, target)
      counts
    after
      GenServer.stop(postgres)
      Snapshot.discard(partial)
    end
  end

  # A build started during the import may have made the target. A second name
  # fails where a rename would replace that file.
  defp publish!(partial, target) do
    free!(target)
    File.ln!(partial, target)
  end

  # Postgrex would fill in what is missing, and could end up at a live server.
  defp source!(source) do
    for keys <- [[:hostname, :socket_dir], [:port], [:database], [:username]],
        not Enum.any?(keys, &source[&1]),
        do: raise(ArgumentError, "the source needs #{Enum.join(keys, " or ")}")

    Keyword.merge(source, pool_size: 1, parameters: [default_transaction_read_only: "on"])
  end

  # Nor may a file SQLite keeps beside a database be there. It would go into the new one.
  defp free!(target) do
    for suffix <- ["", "-wal", "-shm", "-journal"],
        path = target <> suffix,
        File.exists?(path),
        do: raise("#{path} exists already")
  end

  defp with_file(repo, path, fun) do
    {:ok, pid} =
      repo.start_link(
        database: path,
        pool: DBConnection.ConnectionPool,
        pool_size: 1,
        foreign_keys: :off,
        # So one file holds everything when it gets its name.
        journal_mode: :delete,
        timeout: :infinity,
        log: false
      )

    try do
      fun.()
    after
      Supervisor.stop(pid)
    end
  end

  defp snapshot!(postgres, repo) do
    begin = "SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY"

    {:ok, counts} =
      Postgrex.transaction(
        postgres,
        fn postgres ->
          Postgrex.query!(postgres, begin, [])
          import!(postgres, repo)
        end,
        timeout: :infinity
      )

    counts
  end

  defp import!(postgres, repo) do
    migrations = Application.app_dir(:ontic, "priv/sqlite/migrations")
    version = same_version!(postgres, repo, migrations)
    tables = tables!(postgres, repo, if(version == :older, do: @added, else: []))

    for {table, _} <- tables, do: lite!(repo, ~s(DELETE FROM "#{table}"))

    broken = unchecked(postgres, tables) ++ Enum.flat_map(tables, &copy!(postgres, repo, &1))
    continue_ids!(postgres, repo)

    # The triggers name tables a later migration may add. Then the migrate makes them.
    if version == :newest, do: Triggers.refresh!(repo)
    {:ok, _} = Pool.count_for_planner(repo, timeout: :infinity)

    # A row SQLite did not take has nothing to compare with.
    counts = if broken == [], do: Map.new(tables, &{elem(&1, 0), compare!(postgres, repo, &1)})
    broken = Enum.uniq(broken ++ orphans(repo, tables))
    if broken != [], do: raise(refusal(broken))
    if version == :older, do: rename_owner!(repo)

    case lite!(repo, "PRAGMA integrity_check") do
      [["ok"]] -> counts
      found -> raise "the new file is damaged: #{found |> List.flatten() |> Enum.join(", ")}"
    end
  end

  defp refusal(broken) do
    lines = for {table, constraint, id} <- broken, do: "\n  #{table} #{id} breaks #{constraint}"
    "SQLite refuses these rows. Fix them in Postgres and import again.#{Enum.sort(lines)}"
  end

  defp pg!(postgres, sql), do: Postgrex.query!(postgres, sql, [], timeout: :infinity).rows

  defp stream(postgres, sql) do
    postgres
    |> Postgrex.stream(sql, [], max_rows: @chunk, timeout: :infinity)
    |> Stream.flat_map(& &1.rows)
  end

  defp lite!(repo, sql, params \\ []), do: repo.query!(sql, params, write: true).rows

  # No trigger is there yet, so no rename leaves history.
  defp rename_owner!(repo) do
    for {table, column, current, rows} <- @owner_tags do
      sql = ~s|UPDATE "#{table}" SET "#{column}" = ? WHERE "#{column}" = ? AND #{rows}|
      lite!(repo, sql, [current, LegacyOwner.old(current)])
    end
  end

  # Brings the file to the migration Postgres is at, or to the first one when
  # Postgres is a little older. Gives :newest, :behind or :older.
  defp same_version!(postgres, repo, migrations) do
    [[theirs]] = pg!(postgres, "SELECT max(version) FROM schema_migrations")
    versions = for {_, version, _} <- Ecto.Migrator.migrations(repo, [migrations]), do: version
    {first, last} = Enum.min_max(versions)
    older? = theirs in @oldest..(first - 1)

    (older? or theirs in versions) ||
      raise "Postgres is at migration #{theirs}, and this build takes one from #{@oldest} to #{last}"

    Ecto.Migrator.run(repo, migrations, :up, to: max(theirs, first), log: false)

    cond do
      older? -> :older
      theirs == last -> :newest
      true -> :behind
    end
  end

  # Each table with its columns, as both sides have them. SQLite alone may have `added`.
  defp tables!(postgres, repo, added) do
    theirs = pg!(postgres, @postgres_columns)
    theirs = for [t, c | rest] <- theirs, t not in @only_postgres, do: {{t, c}, rest}
    ours = lite!(repo, @sqlite_columns)
    ours = for [t, c | rest] <- ours, t not in @only_sqlite, into: %{}, do: {{t, c}, rest}

    keys = Enum.map(theirs, &elem(&1, 0))
    stop!(for {t, c} <- keys -- Map.keys(ours), do: "#{t}.#{c} is only in Postgres")
    stop!(for {t, c} <- (Map.keys(ours) -- keys) -- added, do: "#{t}.#{c} is only in SQLite")

    columns =
      for {{table, name}, [type, made?, place]} <- theirs do
        [declared, hidden] = ours[{table, name}]
        kind = if made? == hidden in [2, 3], do: kind(type, declared)
        %{table: table, name: name, kind: kind, made?: made?, place: place}
      end

    stop!(for %{kind: nil} = c <- columns, do: "#{c.table}.#{c.name} has another type in each")
    times = for %{kind: :time} = c <- columns, do: c
    times = Enum.group_by(times, & &1.table, & &1.name)

    columns
    |> Enum.map(fn
      %{table: "change_rows", name: "old"} = column -> %{column | kind: {:old, times}}
      column -> column
    end)
    |> Enum.group_by(& &1.table)
    |> Enum.sort()
  end

  defp stop!([]), do: :ok
  defp stop!(problems), do: raise("the schemas differ: #{Enum.join(problems, ", ")}")

  # How a column goes over. Oban's own SQLite migration declares its lists and
  # maps JSON. Ecto stores a list of maps as a list of JSON strings.
  defp kind("bool", "BOOL"), do: :bool
  defp kind("bytea", "BLOB"), do: :bytes
  defp kind("int" <> _, "INTEGER"), do: :integer
  defp kind(type, "TEXT") when type in ["text", "varchar"], do: :text
  defp kind("uuid", "TEXT"), do: :uuid
  defp kind("timestamp", "TEXT"), do: :time
  defp kind("date", "TEXT"), do: :date
  defp kind("float8", "REAL"), do: :float
  defp kind("jsonb", type) when type in ["JSON_TEXT", "JSON"], do: :json
  defp kind("jsonb", "JSON_TEXT_LIST"), do: :maps
  defp kind("_jsonb", type) when type in ["JSON_TEXT_LIST", "JSON"], do: :maps
  defp kind(type, to) when type in ["_text", "_uuid"] and to in ["JSON_TEXT", "JSON"], do: :list
  defp kind(_type, _declared), do: nil

  # A column in Postgres. No process runs a job while Ontic is stopped.
  defp source(%{table: "oban_jobs", name: "state"}),
    do: "(CASE state WHEN 'executing' THEN 'available' ELSE state::text END)"

  defp source(%{table: "oban_jobs", name: "attempt"}),
    do: "(CASE state WHEN 'executing' THEN greatest(attempt - 1, 0) ELSE attempt END)"

  # Oban allows no null in these on SQLite. A job that never ran has one in Postgres.
  defp source(%{table: "oban_jobs", name: name}) when name in ["attempted_by", "meta", "tags"],
    do: ~s|coalesce(t."#{name}", '{}')|

  defp source(%{name: name}), do: ~s(t."#{name}")

  defp key(columns), do: columns |> Enum.filter(& &1.place) |> Enum.sort_by(& &1.place)

  defp id_sql(columns),
    do: "concat_ws(' ', #{Enum.map_join(key(columns), ", ", &~s(t."#{&1.name}"))})"

  defp select(table, columns, sql, order),
    do: ~s(SELECT #{Enum.map_join(columns, ", ", sql)} FROM "#{table}" t ORDER BY #{order})

  # Text sorts by its bytes in SQLite, and by the server's language in Postgres.
  defp by_key(columns, collate \\ "") do
    Enum.map_join(key(columns), ", ", fn %{name: name, kind: kind} ->
      ~s(t."#{name}") <> if(kind == :text, do: collate, else: "")
    end)
  end

  # The copy

  # Gives the rows SQLite refused, each with the constraint it breaks.
  defp copy!(postgres, repo, {table, columns}) do
    columns = Enum.reject(columns, & &1.made?)
    # A new history row takes a time after that of the row put in last.
    order = if(table == "change_rows", do: "t.at, ", else: "") <> by_key(columns)
    select = select(table, columns, &typed(&1.kind, source(&1)), order)
    marks = "(#{Enum.map_join(columns, ", ", fn _ -> "?" end)})"
    into = ~s|INSERT INTO "#{table}" (#{Enum.map_join(columns, ", ", &~s("#{&1.name}"))}) VALUES |

    {:ok, refused} =
      repo.transaction(fn ->
        postgres
        |> stream(select)
        |> Stream.map(
          &Enum.zip_with(columns, &1, fn column, value -> encode(column.kind, value) end)
        )
        |> Stream.chunk_every(@chunk)
        |> Enum.flat_map(fn rows ->
          sql = into <> Enum.map_join(rows, ", ", fn _ -> marks end)

          case repo.query(sql, Enum.concat(rows), write: true) do
            {:ok, _} -> []
            {:error, _} -> Enum.flat_map(rows, &insert(repo, table, columns, into <> marks, &1))
          end
        end)
      end)

    refused
  end

  defp insert(repo, table, columns, sql, row) do
    case repo.query(sql, row, write: true) do
      {:ok, _} ->
        []

      {:error, %{message: message}} ->
        message =~ "constraint failed" || raise "could not write to #{table}: #{message}"
        # Put it in all the same, so the rows that point at it are not named too.
        lite!(repo, "PRAGMA ignore_check_constraints = ON")
        repo.query(sql, row, write: true)
        lite!(repo, "PRAGMA ignore_check_constraints = OFF")

        [{table, String.replace(message, " constraint failed", ""), id(columns, row)}]
    end
  end

  defp id(columns, row) do
    values = for {%{place: place}, value} <- Enum.zip(columns, row), place, do: {place, value}
    values |> Enum.sort() |> Enum.map_join(" ", &elem(&1, 1))
  end

  defp typed(kind, sql) when kind in [:text, :json], do: "#{sql}::text"
  defp typed(:maps, sql), do: "to_jsonb(#{sql})::text"
  defp typed(:list, sql), do: "#{sql}::text[]"
  defp typed({:old, _times}, sql), do: with_table(sql)
  defp typed(_kind, sql), do: sql

  # A history row's old values with the table they are from.
  defp with_table(sql),
    do: "CASE WHEN #{sql} IS NOT NULL THEN jsonb_build_array(t.table_name, #{sql})::text END"

  defp encode(_kind, nil), do: nil
  defp encode(:bool, value), do: if(value, do: 1, else: 0)
  defp encode(:bytes, value), do: {:blob, value}
  defp encode(:uuid, value), do: Ecto.UUID.load!(value)
  defp encode(:time, value), do: time(value)
  defp encode(:date, value), do: Date.to_iso8601(value)
  defp encode(:json, value), do: value |> decode!() |> Jason.encode!()
  defp encode(:list, value), do: Jason.encode!(value)

  defp encode(:maps, value) do
    maps = decode!(value)
    is_list(maps) || raise "a list of maps holds something else"
    maps |> Enum.map(&(&1 && Jason.encode!(&1))) |> Jason.encode!()
  end

  defp encode({:old, times}, value) do
    [table, old] = decode!(value)

    for name <- Map.get(times, table, []), is_binary(old[name]), reduce: old do
      old -> Map.update!(old, name, &(&1 |> NaiveDateTime.from_iso8601!() |> time()))
    end
    |> Jason.encode!()
  end

  defp encode(_kind, value), do: value

  # A number with a fraction goes over as Postgres wrote it. A float would drop digits.
  defp decode!(text) do
    {value, _, ""} = :json.decode(text, nil, %{float: &Jason.Fragment.new/1, null: nil})
    value
  end

  # As Ecto writes one, with all six digits.
  defp time(%{microsecond: {microsecond, _}} = at) do
    %{at | microsecond: {microsecond, 6}}
    |> DateTime.from_naive!("Etc/UTC")
    |> DateTime.to_iso8601()
  end

  # A new job's id comes after every id Postgres gave out, also after a deleted one's.
  defp continue_ids!(postgres, repo) do
    for [table, last] <- pg!(postgres, @last_ids), last != nil do
      seen = lite!(repo, "SELECT seq FROM sqlite_sequence WHERE name = ?", [table])
      last = Enum.max([last | List.flatten(seen)])
      lite!(repo, "DELETE FROM sqlite_sequence WHERE name = ?", [table])
      lite!(repo, "INSERT INTO sqlite_sequence (name, seq) VALUES (?, ?)", [table, last])
    end
  end

  # The rows that break a check Postgres never ran on them. SQLite names only
  # the first check a row breaks.
  defp unchecked(postgres, tables) do
    for [table, constraint, check] <- pg!(postgres, @not_valid),
        {^table, columns} <- tables,
        [id] <-
          pg!(postgres, ~s|SELECT #{id_sql(columns)} FROM "#{table}" t WHERE NOT (#{check})|),
        do: {table, "CHECK: #{constraint}", id}
  end

  defp orphans(repo, tables) do
    for [table, row, parent, n] <- lite!(repo, "PRAGMA foreign_key_check"),
        {^table, columns} <- tables do
      from = ~s|SELECT group_concat("from", ', ') FROM pragma_foreign_key_list(?) WHERE id = ?|
      [[from]] = lite!(repo, from, [table, n])
      [[id]] = lite!(repo, ~s|SELECT #{id_sql(columns)} FROM "#{table}" t WHERE rowid = ?|, [row])
      {table, "the foreign key on #{from} to #{parent}", id}
    end
  end

  # The comparison
  #
  # It shares no conversion with the copy. Postgres itself turns each value into
  # text here, SQLite says what it holds and as what type, and another JSON
  # parser reads both. So a value the copy got wrong differs.

  # Gives the number of rows, all of them the same on both sides.
  defp compare!(postgres, repo, {table, columns}) do
    collated = by_key(columns, ~s( COLLATE "C"))
    theirs = select(table, columns, &expected(&1.kind, source(&1)), collated)
    ours = select(table, columns, &stored(&1.kind, ~s(t."#{&1.name}")), by_key(columns))

    {:ok, count} =
      repo.transaction(fn ->
        [
          postgres
          |> stream(theirs)
          |> Stream.map(&read(columns, &1, fn kind, v -> expect(kind, v) end)),
          repo
          |> SQL.stream(ours, [])
          |> Stream.flat_map(& &1.rows)
          |> Stream.map(&read(columns, &1, fn kind, v -> found(kind, v) end))
        ]
        |> Enum.map(&Stream.concat(&1, Stream.cycle([nil])))
        |> Stream.zip()
        |> Enum.reduce_while(0, fn
          {nil, nil}, count -> {:halt, count}
          {row, row}, count -> {:cont, count + 1}
          {theirs, ours}, _count -> raise difference(table, columns, theirs, ours)
        end)
      end)

    count
  end

  defp difference(table, columns, theirs, ours) when is_list(theirs) and is_list(ours) do
    {column, _, _} =
      [columns, theirs, ours] |> Enum.zip() |> Enum.find(fn {_, a, b} -> a !== b end)

    "#{table} #{id(columns, theirs)} went over wrong in #{column.name}"
  end

  defp difference(table, _columns, theirs, _ours),
    do: "#{table} has more rows in #{if theirs, do: "Postgres", else: "SQLite"}"

  defp expected(:bool, sql), do: "#{sql}::int"
  defp expected(kind, sql) when kind in [:integer, :float], do: sql
  defp expected(:bytes, sql), do: "encode(#{sql}, 'hex')"
  defp expected(:time, sql), do: ~s|to_char(#{sql}, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"')|
  defp expected(kind, sql) when kind in [:maps, :list], do: "to_jsonb(#{sql})::text"
  defp expected({:old, _times}, sql), do: with_table(sql)
  defp expected(_kind, sql), do: "#{sql}::text"

  defp stored(kind, sql) when kind in [:bool, :integer], do: of_type(sql, "integer", sql)
  defp stored(:float, sql), do: of_type(sql, "real", sql)
  defp stored(:bytes, sql), do: of_type(sql, "blob", "lower(hex(#{sql}))")
  defp stored(_kind, sql), do: of_type(sql, "text", sql)

  defp of_type(sql, type, value),
    do:
      "CASE typeof(#{sql}) WHEN '#{type}' THEN #{value} WHEN 'null' THEN NULL ELSE 'not #{type}' END"

  defp read(columns, row, read) do
    Enum.zip_with(columns, row, fn
      _column, nil -> nil
      %{kind: kind}, value -> read.(kind, value)
    end)
  end

  defp expect({:old, times}, value) do
    [table, old] = json(value)

    for name <- Map.get(times, table, []), is_binary(old[name]), reduce: old do
      old -> Map.update!(old, name, &six_digits/1)
    end
  end

  defp expect(kind, value) when kind in [:json, :list, :maps], do: json(value)
  defp expect(_kind, value), do: value

  # Each map must be a string of JSON.
  defp found(:maps, value) do
    for map <- json(value) do
      cond do
        is_binary(map) -> json(map)
        map == :null -> :null
        true -> :not_a_string
      end
    end
  end

  defp found(kind, value)
       when kind in [:text, :uuid, :time, :date, :bool, :integer, :float, :bytes],
       do: value

  defp found(_json, value), do: json(value)

  defp json(text) do
    {value, _, ""} = :json.decode(text, nil, %{float: &exact/1})
    value
  catch
    :error, _ -> {:not_json, byte_size(text)}
  end

  # A float would round both sides alike, and hide digits the copy lost.
  defp exact(number) do
    %{sign: sign, coef: coef, exp: exp} =
      Decimal.new(number, max_digits: :infinity, max_exponent: :infinity)

    trim(sign * coef, exp)
  end

  defp trim(0, _exp), do: {:decimal, 0, 0}
  defp trim(coef, exp) when rem(coef, 10) == 0, do: trim(div(coef, 10), exp + 1)
  defp trim(coef, exp), do: {:decimal, coef, exp}

  defp six_digits(at) do
    [seconds | rest] = at |> String.trim_trailing("Z") |> String.split(".")
    "#{seconds}.#{rest |> Enum.join() |> String.pad_trailing(6, "0")}Z"
  end
end
