defmodule Ontic.Host.ImportPostgresHostTest do
  # The importer from Postgres, on a scratch server of its own that holds every
  # migration and made-up rows for every table (Ontic.PostgresRows). Each test
  # imports a copy of that database into a new SQLite file.
  use ExUnit.Case, async: false

  alias Ecto.Adapters.{Postgres, SQLite3}
  alias Ontic.PostgresRows, as: Rows
  alias Ontic.Repo.ImportPostgres
  alias Ontic.ScratchPostgres, as: PG

  @moduletag :host
  @moduletag spec: "ontic.platform.sqlite_import"
  @moduletag timeout: 180_000

  defmodule Source do
    use Ecto.Repo, otp_app: :ontic, adapter: Ecto.Adapters.Postgres

    @impl true
    def init(_context, config) do
      types = [:migration_primary_key, :migration_foreign_key, :migration_timestamps]
      {:ok, Keyword.merge(config, Keyword.take(Ontic.Repo.config(), types))}
    end
  end

  defmodule Sqlite do
    use Ontic.SqliteRepo
  end

  defmodule Second do
    use Ontic.SqliteRepo
  end

  @queries [:ontic, :host, :import_postgres_host_test, :sqlite, :query]
  @stamp "2026-12-25T01:02:03.000040Z"

  setup_all do
    pg = PG.start!()
    on_exit(fn -> PG.stop(pg) end)
    source = [hostname: "127.0.0.1", port: pg.port, username: System.get_env("USER")]
    filled = [database: "filled"] ++ source

    :ok = Postgres.storage_up(filled)
    {:ok, repo} = Source.start_link([log: false, pool_size: 2] ++ filled)

    # Each migration's module may be loaded already, and Elixir says so.
    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      Ecto.Migrator.run(Source, "priv/repo/migrations", :up, all: true, log: false)
    end)

    Supervisor.stop(repo)
    {:ok, conn} = Postgrex.start_link(filled)
    Rows.fill!(conn)
    GenServer.stop(conn)
    %{source: source, port: pg.port}
  end

  setup %{source: source} do
    source = [database: "t#{System.unique_integer([:positive])}"] ++ source
    :ok = Postgres.storage_up([template: "filled"] ++ source)
    conn = start_supervised!({Postgrex, source})
    target = Path.join(Ontic.TestTmp.dir!("import"), "ontic.db")
    %{source: source, conn: conn, target: target}
  end

  defp import!(source, target, opts \\ []) do
    test = self()

    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      send(test, {:counts, ImportPostgres.run!(Sqlite, source, target, opts)})
    end)

    assert_received {:counts, counts}
    counts
  end

  defp open!(target), do: Ontic.SqliteRepo.open!(Sqlite, target)
  defp lite(sql, params \\ []), do: Sqlite.query!(sql, params).rows
  defp pg(conn, sql, params \\ []), do: Postgrex.query!(conn, sql, params).rows

  # Runs `sql` with the ledger's triggers and the foreign keys off.
  defp force(conn, sql) do
    pg(conn, "SET session_replication_role = replica")
    pg(conn, sql)
    pg(conn, "SET session_replication_role = DEFAULT")
  end

  # Nothing under the final name, and nothing left beside it.
  defp refuses!(source, target, message, opts \\ []) do
    error = assert_raise RuntimeError, message, fn -> import!(source, target, opts) end
    assert File.ls!(Path.dirname(target)) == []
    error.message
  end

  test "every column of every table reads as it did, and is stored as a SQLite build stores it",
       %{source: source, conn: conn, target: target} do
    force(conn, "UPDATE setup_claims SET token_digest = '' WHERE consumed_at IS NULL")
    counts = import!(source, target)
    assert File.ls!(Path.dirname(target)) == ["ontic.db"]
    assert Bitwise.band(File.stat!(target).mode, 0o777) == 0o600
    refute Enum.any?(counts, fn {_table, count} -> count == 0 end)

    open!(target)
    assert [[_ | _] | _] = lite("SELECT stat FROM sqlite_stat1 WHERE tbl = 'facts'")
    schemas = schemas()
    # The rest are tables the app reads by name.
    assert length(schemas) > 80

    for schema <- schemas, table = schema.__schema__(:source) do
      fields = schema.__schema__(:fields)
      types = Enum.map(fields, &schema.__schema__(:type, &1))
      columns = Enum.map_join(fields, ", ", &~s("#{schema.__schema__(:field_source, &1)}"))
      key = Enum.map_join(schema.__schema__(:primary_key), ", ", &~s("#{&1}"))

      where = if table == "oban_jobs", do: "WHERE state <> 'executing'", else: ""
      theirs = pg(conn, ~s(SELECT #{columns} FROM "#{table}" #{where} ORDER BY #{collated(key)}))
      where = if table == "oban_jobs", do: "WHERE state <> 'available'", else: ""
      ours = lite(~s(SELECT #{columns} FROM "#{table}" #{where} ORDER BY #{key}))
      assert length(theirs) == length(ours)

      for {theirs, ours} <- Enum.zip(theirs, ours),
          {field, type, before, stored} <- Enum.zip([fields, types, theirs, ours]) do
        loaded = Ecto.Type.adapter_load(SQLite3, type, stored)

        # Oban's SQLite table takes an empty one where Postgres has none.
        unless table == "oban_jobs" and before == nil and stored != nil,
          do:
            assert(
              {table, field, loaded} ==
                {table, field, Ecto.Type.adapter_load(Postgres, type, before)}
            )

        with {:ok, value} <- loaded do
          {:ok, dumped} = Ecto.Type.adapter_dump(SQLite3, type, value)
          assert {table, field, stored} == {table, field, plain(dumped)}
        end
      end
    end
  end

  defp collated(key), do: if(key == ~s("name"), do: key <> ~s( COLLATE "C"), else: key)
  defp plain(%Date{} = day), do: Date.to_iso8601(day)
  defp plain({:blob, bytes}), do: bytes
  defp plain(value), do: value

  defp schemas do
    {:ok, modules} = :application.get_key(:ontic, :modules)

    for module <- [Oban.Job | modules],
        Code.ensure_loaded?(module) and function_exported?(module, :__schema__, 1),
        module.__schema__(:source) != nil,
        do: module
  end

  test "history, the owner's look, search and a private watch message arrive as they were",
       %{source: source, conn: conn, target: target} do
    {:ok, change} =
      Postgrex.transaction(conn, fn conn ->
        id = Ecto.UUID.generate()
        pg(conn, "SELECT set_config('ontic.change_id', $1, true)", [id])

        pg(
          conn,
          "INSERT INTO changes (id, actor_kind, actor_id, at) VALUES ($1, 'owner', 'o', '2026-12-25')",
          [Ecto.UUID.dump!(id)]
        )

        pg(conn, "UPDATE agents SET name = 'Renamed' WHERE archived_at IS NOT NULL")
        pg(conn, "UPDATE look_tokens SET light = 'oklch(0 0 0)' WHERE name = 'bubble'")
        id
      end)

    # A JSON null is a value, which IS NULL does not find.
    force(conn, "UPDATE facts SET value = 'null' WHERE value IS NOT NULL")

    # Its session is in a table that comes later, and no profile there is personal.
    force(conn, """
    UPDATE session_inbox SET by = 'peer', via = 'watches', delivered_at = NULL,
      attachments = '{"watch_domain": "personal"}' WHERE id = '#{Rows.id("session_inbox", 1)}'
    """)

    counts = import!(source, target)
    [[history]] = pg(conn, "SELECT count(*) FROM change_rows")
    assert counts["change_rows"] == history
    open!(target)

    assert [[history]] == lite("SELECT count(*) FROM change_rows")
    assert [["oklch(0 0 0)"]] = lite("SELECT light FROM look_tokens WHERE name = 'bubble'")

    assert [[_text, nil]] =
             lite(
               "SELECT text, delivered_at FROM session_inbox WHERE attachments ->> 'watch_domain' = 'personal'"
             )

    assert [["null"]] = lite("SELECT value FROM facts WHERE value IS NOT NULL")

    # Postgres wrote these without a zone and without the last zeros.
    [[old]] =
      lite("SELECT old FROM change_rows WHERE change_id = ? AND table_name = 'agents'", [change])

    assert %{"inserted_at" => @stamp, "archived_at" => @stamp, "name" => "Ünï" <> _} =
             Jason.decode!(old)

    # The newest history row went in last, since the next one takes a time after it.
    assert lite("SELECT at FROM change_rows ORDER BY rowid DESC LIMIT 1") ==
             lite("SELECT max(at) FROM change_rows")

    assert [[1]] =
             lite(
               "SELECT count(*) FROM search_agents_words WHERE search_agents_words MATCH 'renamed'"
             )

    assert [[1, nil]] = lite("SELECT one, change_id FROM current_change")

    assert_raise Exqlite.Error, ~r/without a change record/, fn ->
      Sqlite.query!("UPDATE agents SET name = 'x'", [], write: true)
    end
  end

  test "jobs keep their ids, a running one can run again, and new ids and defaults go on",
       %{source: source, conn: conn, target: target} do
    [running, waiting] = conn |> pg("SELECT id FROM oban_jobs ORDER BY id") |> List.flatten()
    pg(conn, "UPDATE oban_jobs SET attempt = 3, max_attempts = 3 WHERE id = $1", [running])
    pg(conn, ~s|UPDATE oban_jobs SET args = '{"to": "a"}' WHERE id = $1|, [waiting])
    # A job Postgres ran and deleted had a higher id than those left.
    last = waiting + 1000
    pg(conn, "SELECT setval('oban_jobs_id_seq', $1)", [last])

    import!(source, target)
    open!(target)

    assert [[^running, "available", 2, _], [^waiting, "scheduled", 2, "[]"]] =
             lite("SELECT id, state, attempt, attempted_by FROM oban_jobs ORDER BY id")

    start_supervised!(
      {Oban,
       name: __MODULE__.Oban,
       repo: Sqlite,
       engine: Ontic.Oban.LiteEngine,
       prefix: false,
       notifier: Oban.Notifiers.PG,
       peer: Oban.Peers.Isolated,
       testing: :manual}
    )

    unique = [keys: [:to], period: :infinity, states: :incomplete]
    insert! = &Oban.insert!(__MODULE__.Oban, Oban.Job.new(%{to: &1}, worker: "W", unique: unique))
    assert %{id: ^waiting, conflict?: true} = insert!.("a")
    assert insert!.("b").id == last + 1

    # Every table that counts its own ids is one of these.
    assert [["oban_jobs", _]] = lite("SELECT * FROM sqlite_sequence")
    assert [[work]] = lite("SELECT DISTINCT domain_id FROM projects")
    assert [[^work]] = lite("SELECT id FROM domains WHERE slug = 'work'")

    Sqlite.query!(
      "INSERT INTO instances (id, name, inserted_at, updated_at) VALUES ('i', 'i', 'i', 'i')",
      [],
      write: true
    )

    assert [[0, "[]"]] = lite("SELECT self, domains FROM instances WHERE id = 'i'")
  end

  test "a check run names every row SQLite would refuse, each under each rule it breaks",
       %{source: source, conn: conn, target: target} do
    fact = Rows.id("facts", 1)
    session = Rows.id("sessions", 1)

    old = [
      {"facts", "facts_valid_range", "valid_from = '2026-12-02', valid_to = '2026-12-01'"},
      {"sessions", "sessions_end_reason", "end_reason = 'gone'"},
      {"sessions", "sessions_council_position", "council_position = -1"}
    ]

    checks =
      for {table, name, _set} <- old do
        sql = "SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = $1"
        [[check]] = pg(conn, sql, [name])
        pg(conn, "ALTER TABLE #{table} DROP CONSTRAINT #{name}")
        {table, name, String.replace(check, " NOT VALID", "")}
      end

    for {table, _name, set} <- old,
        do: force(conn, "UPDATE #{table} SET #{set} WHERE id = '#{Rows.id(table, 1)}'")

    for {table, name, check} <- checks,
        do: pg(conn, "ALTER TABLE #{table} ADD CONSTRAINT #{name} #{check} NOT VALID")

    # Rows Postgres holds apart and SQLite does not.
    force(
      conn,
      "UPDATE accounts SET external_id = 'same', system = 'slack_user', workspace = nullif(id::text, '#{Rows.id("accounts", 1)}')"
    )

    force(conn, "UPDATE accounts SET workspace = '' WHERE workspace IS NOT NULL")
    turn = Rows.id("turns", 1)
    force(conn, "UPDATE turns SET session_id = '#{Rows.id("sessions", 9)}' WHERE id = '#{turn}'")

    message = refuses!(source, target, ~r/SQLite refuses these rows/, check: true)

    assert [
             "accounts " <> account,
             "facts " <> _,
             "sessions " <> _,
             "sessions " <> _,
             "turns " <> _
           ] =
             lines = message |> String.split("\n  ") |> tl()

    assert account =~ "breaks UNIQUE: index 'accounts_system_workspace_external_id_index'"

    assert tl(lines) == [
             "facts #{fact} breaks CHECK: facts_valid_range",
             "sessions #{session} breaks CHECK: sessions_council_position",
             "sessions #{session} breaks CHECK: sessions_end_reason",
             "turns #{turn} breaks the foreign key on session_id to sessions"
           ]
  end

  test "a check run that finds nothing keeps no file, and a target that exists is left alone",
       %{source: source, target: target} do
    assert %{"facts" => 2} = import!(source, target, check: true)
    assert File.ls!(Path.dirname(target)) == []

    for path <- [target, target <> "-wal"] do
      File.write!(path, "mine")
      assert_raise RuntimeError, ~r/exists already/, fn -> import!(source, target) end
      assert File.read!(path) == "mine"
      File.rm!(path)
    end
  end

  test "a second run during the first leaves its file alone, and the first to finish keeps the name",
       %{source: source, target: target} do
    test = self()

    second = fn opts ->
      after_sql("PRAGMA integrity_check", fn ->
        [partial] = File.ls!(Path.dirname(target))
        send(test, {:mode, File.stat!(Path.join(Path.dirname(target), partial)).mode})
        send(test, {:second, ImportPostgres.run!(Second, source, target, opts)})
      end)
    end

    second.(check: true)
    counts = import!(source, target)
    assert_received {:second, ^counts}
    assert_received {:mode, mode}
    assert Bitwise.band(mode, 0o777) == 0o600
    assert File.ls!(Path.dirname(target)) == ["ontic.db"]
    open!(target)
    assert [[2]] = lite("SELECT count(*) FROM facts")
    stop_supervised!(Sqlite)
    # Closing it can leave a -wal beside it, which an import refuses.
    for name <- File.ls!(Path.dirname(target)),
        do: File.rm!(Path.join(Path.dirname(target), name))

    second.([])
    assert_raise RuntimeError, ~r/exists already/, fn -> import!(source, target) end
    assert_received {:second, ^counts}
    assert File.ls!(Path.dirname(target)) == ["ontic.db"]
    open!(target)
    assert [[2]] = lite("SELECT count(*) FROM facts")
  end

  test "a file that appears at the target during the import is left alone",
       %{source: source, target: target} do
    for path <- [target, target <> "-wal"] do
      after_sql("CREATE TRIGGER", fn -> File.write!(path, "mine") end)
      assert_raise RuntimeError, ~r/exists already/, fn -> import!(source, target) end
      assert File.ls!(Path.dirname(target)) == [Path.basename(path)]
      assert File.read!(path) == "mine"
      File.rm!(path)
    end
  end

  test "a JSON number keeps every digit, and one that lost some stops it by row",
       %{source: source, conn: conn, target: target} do
    fact = Rows.id("facts", 1)

    numbers =
      ~w(0.44373600000000002 0.1000000000000000055511151231257827 12345678901234567.5) ++
        ["1.5#{String.duplicate("0", 40)}", "0.0", "-0.1", "12345678901234567890"]

    small = "[1e-400, 1e-7, 1.5e300, 5e-324, null]"
    json = ~s({"n": [#{Enum.join(numbers, ", ")}], "small": #{small}})
    force(conn, "UPDATE facts SET value = '#{json}' WHERE id = '#{fact}'")

    # A run that finds a digit gone.
    after_sql("CREATE TRIGGER", fn ->
      sql = "UPDATE facts SET value = replace(value, '0.44373600000000002', '0.443736')"
      Sqlite.query!(sql, [], write: true)
    end)

    refuses!(source, target, ~r/facts #{fact} went over wrong in value/)

    import!(source, target)
    open!(target)
    [[value]] = lite("SELECT value FROM facts WHERE id = ?", [fact])
    assert value =~ ~s("n":[#{Enum.join(numbers, ",")}])
  end

  test "a folder that is not there yet is made", %{source: source, target: target} do
    target = Path.join([Path.dirname(target), "new", "folder", "ontic.db"])
    import!(source, target)
    assert File.ls!(Path.dirname(target)) == ["ontic.db"]
  end

  test "a source is named in full, so no default leads to a live server", %{
    source: source,
    target: target
  } do
    for key <- [:hostname, :port, :database, :username] do
      assert_raise ArgumentError, ~r/#{key}/, fn ->
        ImportPostgres.run!(Sqlite, Keyword.delete(source, key), target)
      end
    end
  end

  test "a schema that differs stops it by name", %{source: source, conn: conn, target: target} do
    pg(conn, "CREATE TABLE extra (id uuid PRIMARY KEY)")
    pg(conn, "ALTER TABLE users ADD COLUMN extra text")

    assert refuses!(source, target, ~r/schemas differ/) =~
             "extra.id is only in Postgres, users.extra is only in Postgres"

    pg(conn, "DROP TABLE extra")
    pg(conn, "ALTER TABLE users DROP COLUMN extra, DROP COLUMN email")
    assert refuses!(source, target, ~r/schemas differ/) =~ "users.email is only in SQLite"

    pg(conn, "ALTER TABLE users ADD COLUMN email numeric")
    assert refuses!(source, target, ~r/schemas differ/) =~ "users.email has another type in each"

    pg(conn, "INSERT INTO schema_migrations VALUES (29990101000000, now())")
    refuses!(source, target, ~r/Postgres is at migration 29990101000000/)
  end

  # A database of its own, as the Postgres migrations up to `version` make it, with rows.
  defp at_version!(source, version) do
    source = Keyword.put(source, :database, "v#{version}")
    :ok = Postgres.storage_up(source)
    {:ok, repo} = Source.start_link([log: false, pool_size: 2] ++ source)

    ExUnit.CaptureIO.capture_io(:stderr, fn ->
      Ecto.Migrator.run(Source, "priv/repo/migrations", :up, to: version, log: false)
    end)

    Supervisor.stop(repo)
    conn = start_supervised!({Postgrex, source}, id: source[:database])
    Rows.fill!(conn)
    {source, conn}
  end

  test "a database one migration behind goes over, and the migrate brings it up to date",
       %{source: source, target: target} do
    {source, _conn} = at_version!(source, 20_261_225_120_000)
    counts = import!(source, target)
    assert counts["facts"] == 2
    refute Map.has_key?(counts, "command_runs")

    Ontic.SqliteRepo.migrate!(Sqlite, target)
    open!(target)
    assert [[2]] = lite("SELECT count(*) FROM facts")
    assert [[0]] = lite("SELECT count(*) FROM command_runs")
  end

  test "a database of 0.1.6 goes over with the owner's new tag, and an older one is refused",
       %{source: source, target: target} do
    {source, conn} = at_version!(source, 20_261_218_181_830)
    [old, old_end] = Enum.map(["owner", "ended_by_owner"], &Ontic.Compat.LegacyOwner.old/1)
    session = Rows.id("sessions", 1)
    turn = Rows.id("turns", 1)
    change = Rows.id("changes", 1)
    agent = Rows.id("changes", 2)

    force(conn, "UPDATE turns SET by = '#{old}', stop_reason = '#{old_end}' WHERE id = '#{turn}'")
    force(conn, "UPDATE sessions SET end_reason = '#{old_end}' WHERE id = '#{session}'")

    force(
      conn,
      "UPDATE changes SET actor_kind = '#{old}', actor_id = '#{old}' WHERE id = '#{change}'"
    )

    force(
      conn,
      "UPDATE changes SET actor_kind = 'system', actor_id = '#{old}' WHERE id = '#{agent}'"
    )

    counts = import!(source, target)
    [[turns]] = pg(conn, "SELECT count(*) FROM turns")
    assert counts["turns"] == turns
    # Postgres keeps the old words.
    assert [[^old]] = pg(conn, "SELECT by FROM turns WHERE id = '#{turn}'")

    Ontic.SqliteRepo.migrate!(Sqlite, target)
    open!(target)

    assert [["owner", "ended_by_owner"]] =
             lite("SELECT by, stop_reason FROM turns WHERE id = ?", [turn])

    assert [["ended_by_owner"]] = lite("SELECT end_reason FROM sessions WHERE id = ?", [session])

    assert [["owner", "owner"]] =
             lite("SELECT actor_kind, actor_id FROM changes WHERE id = ?", [change])

    # Another actor of that name is not the owner.
    assert [["system", ^old]] =
             lite("SELECT actor_kind, actor_id FROM changes WHERE id = ?", [agent])

    assert [[nil, nil]] = lite("SELECT DISTINCT settled_at, snoozed_until FROM agents")
    assert [[0]] = lite("SELECT DISTINCT sent_by_agent FROM fact_candidates")
    stop_supervised!(Sqlite)

    pg(conn, "DELETE FROM schema_migrations WHERE version = 20261218181830")
    older = Path.join(Ontic.TestTmp.dir!("older"), "ontic.db")
    refuses!(source, older, ~r/this build takes one from 20261218181830 to/)
  end

  # Changes the file as soon as the import has sent SQL that starts with `sent`.
  defp after_sql(sent, change) do
    test = self()

    :telemetry.attach(
      "import-fault",
      @queries,
      fn _, _, %{query: query}, _ ->
        if self() == test and String.starts_with?(query, sent) do
          :telemetry.detach("import-fault")
          change.()
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("import-fault") end)
  end

  test "a failure at any step leaves no file", %{source: source, target: target} do
    write = fn sql ->
      for sql <- String.split(sql, "; "), do: Sqlite.query!(sql, [], write: true)
    end

    for {sent, sql, message} <- [
          # The copy, the triggers, the comparison and the check of the file.
          {"DELETE FROM", "DROP TABLE users", ~r/no such table: users/},
          {"CREATE TRIGGER", "DROP TABLE nodes", ~r/no table nodes/},
          {"CREATE TRIGGER", "DELETE FROM users", ~r/users has more rows in Postgres/},
          {"CREATE TRIGGER", "UPDATE users_tokens SET token = CAST(id AS TEXT)",
           ~r/users_tokens .* went over wrong in token/},
          {"CREATE TRIGGER", "UPDATE turns SET inserted_at = replace(inserted_at, '00Z', 'Z')",
           ~r/turns .* went over wrong in inserted_at/},
          {"CREATE TRIGGER", "UPDATE backfill_chunks SET items = '[{}]' WHERE items <> '[]'",
           ~r/backfill_chunks .* went over wrong in items/},
          {"PRAGMA foreign_key_check",
           "PRAGMA ignore_check_constraints = ON; UPDATE users_tokens SET context = 'x'; PRAGMA ignore_check_constraints = OFF",
           ~r/file is damaged/}
        ] do
      after_sql(sent, fn -> write.(sql) end)
      error = assert_raise_any(sql, fn -> import!(source, target) end)
      assert Exception.message(error) =~ message
      assert File.ls!(Path.dirname(target)) == []
    end
  end

  defp assert_raise_any(sql, fun) do
    fun.()
    flunk("nothing failed after #{sql}")
  rescue
    error in ExUnit.AssertionError -> reraise(error, __STACKTRACE__)
    error -> error
  end

  @tag skip: Ontic.DataCase.only(:sqlite)
  @tag timeout: 600_000
  test "a release imports, and the past, the timeline and each undo answer as on Postgres", %{
    port: port
  } do
    dir = Ontic.TestTmp.dir!("history")

    [before, now] =
      for db <- ["postgres", "sqlite"] do
        {output, status} =
          System.cmd(
            "mix",
            ["run", "--no-start", "test/fixtures/sqlite/history.exs", "#{port}", "history", dir],
            env: [{"MIX_ENV", "test"}, {"ONTIC_DB", db}],
            stderr_to_stdout: true
          )

        assert {0, _} = {status, output}
        [_, answers] = Regex.run(~r/^ANSWERS (.*)$/m, output)
        answers |> Base.decode64!() |> :erlang.binary_to_term()
      end

    assert length(Enum.uniq(before.past)) > 4
    assert Enum.any?(before.undone, &match?({_, :ok, _}, &1))
    assert now.timeline == before.timeline
    for {now, before} <- Enum.zip(now.past, before.past), do: assert(now == before)
    for {now, before} <- Enum.zip(now.undone, before.undone), do: assert(now == before)
  end
end
