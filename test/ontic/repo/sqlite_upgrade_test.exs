defmodule Ontic.Repo.SqliteUpgradeTest do
  # An older SQLite file through a later migration, and the triggers made again
  # after it. A Postgres
  # build runs these too, on files of their own.
  use Ontic.DataCase, async: true

  @moduletag :ledger

  alias Ontic.Accounts.UserToken
  alias Ontic.Ledger.Triggers
  alias Ontic.SqliteRepo
  alias Ontic.SqliteSchema

  defmodule Sqlite do
    use Ontic.SqliteRepo
  end

  @ours "priv/sqlite/migrations"
  @sample "test/fixtures/sqlite/migrations"
  @now "2026-12-25T00:00:00.000000Z"

  setup_all do
    dir = Ontic.TestTmp.dir!("sqlite")
    file = Path.join(dir, "new.db")
    SqliteRepo.migrate!(Sqlite, file)
    {:ok, pid} = Sqlite.start_link(database: file, pool: Ontic.Repo.Pool, log: false)
    # The rows may still sit in the file beside it, so a plain copy could miss them.
    Sqlite.query!("VACUUM INTO ?", [Path.join(dir, "copy.db")], write: true)
    Supervisor.stop(pid)
    %{new: Path.join(dir, "copy.db")}
  end

  setup %{new: new} do
    path = Path.join(Ontic.TestTmp.dir!("sqlite"), "test.db")
    File.cp!(new, path)
    %{path: path}
  end

  defp schema!(path) do
    SqliteRepo.open!(Sqlite, path)
    schema = SqliteSchema.read(Sqlite)
    stop_supervised!(Sqlite)
    schema
  end

  # Writes under a change of its own, as Ontic.Ledger does on a SQLite build.
  defp ledgered!(fun) do
    {:ok, id} =
      Sqlite.transaction(fn ->
        id = Ecto.UUID.generate(version: 7)
        change = %{id: id, actor_kind: "system", actor_id: "test", at: @now}
        Sqlite.insert_all("changes", [change])
        Sqlite.query!("UPDATE current_change SET change_id = ?", [id])
        fun.()
        Sqlite.query!("UPDATE current_change SET change_id = NULL")
        id
      end)

    id
  end

  defp insert_agent!(id) do
    ledgered!(fn ->
      Sqlite.insert_all("agents", [
        %{
          id: id,
          slug: "a",
          name: "A",
          kind: "chat",
          version: 1,
          inserted_at: @now,
          updated_at: @now
        }
      ])
    end)
  end

  defp old(change_id) do
    [[old]] = Sqlite.query!("SELECT old FROM change_rows WHERE change_id = ?", [change_id]).rows
    Jason.decode!(old)
  end

  @tag spec: "ontic.platform.sqlite_upgrade"
  test "an older file keeps its rows through a later migration, and history shows the new columns",
       %{path: path} do
    SqliteRepo.open!(Sqlite, path)
    agent = Ecto.UUID.generate()
    group = Ecto.UUID.generate()
    insert_agent!(agent)
    stamps = %{inserted_at: @now, updated_at: @now}
    Sqlite.insert_all("thread_groups", [Map.merge(stamps, %{id: group, name: "Focus"})])

    Sqlite.insert_all("thread_group_members", [
      Map.merge(stamps, %{id: Ecto.UUID.generate(), group_id: group, agent_id: agent})
    ])

    before = SqliteSchema.read(Sqlite)
    stop_supervised!(Sqlite)

    SqliteRepo.migrate!(Sqlite, path, [@ours, @sample])
    SqliteRepo.open!(Sqlite, path)

    # The rebuilt table kept the rows that point at it, and takes its new check.
    assert [[^group]] = Sqlite.query!("SELECT group_id FROM thread_group_members").rows
    long = String.duplicate("n", 90)
    assert {1, _} = Sqlite.update_all("thread_groups", set: [name: long])

    assert_raise Exqlite.Error, ~r/thread_groups_name_length/, fn ->
      Sqlite.update_all("thread_groups", set: [name: ""])
    end

    ledgered!(fn ->
      Sqlite.update_all("agents", set: [motto: "Hi", quiet: 1, badges: ~s(["b"])])
    end)

    change = ledgered!(fn -> Sqlite.update_all("agents", set: [name: "B"]) end)
    assert %{"name" => "A", "motto" => "Hi", "quiet" => true, "badges" => ["b"]} = old(change)

    # Deleting a group still takes its members.
    Sqlite.delete_all("thread_groups")
    assert [] = Sqlite.query!("SELECT group_id FROM thread_group_members").rows

    assert [
             {[:tables, "agents", :columns, "badges"], nil, {"JSON_TEXT", 0, nil, 0, 0}},
             {[:tables, "agents", :columns, "motto"], nil, {"TEXT", 0, nil, 0, 0}},
             {[:tables, "agents", :columns, "quiet"], nil, {"BOOL", 1, _, 0, 0}},
             {[:tables, "thread_groups", :checks], [_], [_]}
           ] = before |> SqliteSchema.diff(SqliteSchema.read(Sqlite)) |> Enum.sort()
  end

  @tag spec: "ontic.access.req.shared_project"
  test "a file of the release before keeps the project a thing leaves from the upgrade on" do
    dir = Ontic.TestTmp.dir!("sqlite")
    before = Path.join(dir, "before")
    File.mkdir_p!(before)
    File.cp!("priv/sqlite/baseline.sql", Path.join(dir, "baseline.sql"))

    for path <- Path.wildcard(@ours <> "/*.exs"), Path.basename(path) < "20261228104506" do
      File.cp!(path, Path.join(before, Path.basename(path)))
    end

    path = Path.join(dir, "test.db")
    SqliteRepo.open!(Sqlite, path)

    :global.trans({SqliteRepo, self()}, fn ->
      Ecto.Migrator.run(Sqlite, [before], :up, all: true, log: false)
    end)

    [thread, agent, one, two, three] = for _ <- 1..5, do: Ecto.UUID.generate()
    insert_agent!(agent)

    home = Ecto.UUID.generate()
    stamps = %{inserted_at: @now, updated_at: @now}
    Sqlite.insert_all("instances", [Map.merge(stamps, %{id: home, name: "home"})])

    projects =
      for id <- [one, two, three],
          do:
            Map.merge(stamps, %{
              id: id,
              slug: id,
              name: id,
              domain: "work",
              home_instance_id: home
            })

    ledgered!(fn -> Sqlite.insert_all("projects", projects) end)
    row = Map.merge(stamps, %{id: thread, project_id: one, agent_id: agent})
    picks = %{harness: "claude", profile: "work", permission: "ask"}
    Sqlite.insert_all("threads", [Map.merge(row, picks)])
    move = &Sqlite.update_all("threads", set: [project_id: &1])
    move.(two)
    stop_supervised!(Sqlite)

    # The release's own upgrade, twice, since each makes the triggers again.
    for _ <- 1..2, do: SqliteRepo.migrate!(Sqlite, path)
    SqliteRepo.open!(Sqlite, path)
    kept = fn -> Sqlite.query!("SELECT thing_id, project_id FROM former_projects").rows end
    # What moved before the upgrade left nothing.
    assert kept.() == []
    move.(three)
    assert kept.() == [[thread, two]]
    ledgered!(fn -> Sqlite.update_all("agents", set: [project_id: one]) end)
    ledgered!(fn -> Sqlite.update_all("agents", set: [project_id: two]) end)
    assert [agent, one] in kept.()
    lead = &ledgered!(fn -> Sqlite.update_all("projects", set: [lead_agent_id: &1]) end)
    lead.(agent)
    lead.(nil)
    led = "SELECT project_id FROM former_projects WHERE led ORDER BY 1"
    assert Sqlite.query!(led).rows == Enum.sort([[one], [two], [three]])

    for sql <- ["DELETE FROM former_projects", "UPDATE former_projects SET project_id = 'x'"] do
      assert_raise Exqlite.Error, ~r/append-only/, fn -> Sqlite.query!(sql, [], write: true) end
    end

    # The thread itself can go. What cannot be noted is not moved.
    Sqlite.query!("DROP TABLE former_projects", [], write: true)
    assert_raise Exqlite.Error, ~r/former_projects/, fn -> move.(one) end
    assert [[^three]] = Sqlite.query!("SELECT project_id FROM threads").rows
    assert {1, _} = Sqlite.delete_all("threads")
  end

  # The browser keeps its cookie through the update, so the row has to answer to the same token.
  @tag spec: "ontic.access.req.device_list"
  test "a sign-in from before the list of devices still signs in after the update" do
    dir = Ontic.TestTmp.dir!("sqlite")
    before = Path.join(dir, "before")
    File.mkdir_p!(before)
    File.cp!("priv/sqlite/baseline.sql", Path.join(dir, "baseline.sql"))

    for path <- Path.wildcard(@ours <> "/*.exs"), Path.basename(path) < "20270101010000" do
      File.cp!(path, Path.join(before, Path.basename(path)))
    end

    path = Path.join(dir, "test.db")
    SqliteRepo.open!(Sqlite, path)

    :global.trans({SqliteRepo, self()}, fn ->
      Ecto.Migrator.run(Sqlite, [before], :up, all: true, log: false)
    end)

    [user, row] = for _ <- 1..2, do: Ecto.UUID.generate()
    in_cookie = :crypto.strong_rand_bytes(32)

    insert =
      "INSERT INTO users (id, email, hashed_password, inserted_at, updated_at) VALUES (?, ?, ?, ?, ?)"

    Sqlite.query!(insert, [user, "owner@example.com", "x", @now, @now], write: true)

    insert =
      "INSERT INTO users_tokens (id, user_id, token, context, inserted_at) VALUES (?, ?, ?, ?, ?)"

    Sqlite.query!(insert, [row, user, {:blob, in_cookie}, "session", @now], write: true)
    stop_supervised!(Sqlite)

    SqliteRepo.migrate!(Sqlite, path)
    SqliteRepo.open!(Sqlite, path)

    assert %UserToken{id: ^row, user_id: ^user, hashed: true, device_id: nil} =
             Sqlite.one(UserToken.by_token_query(in_cookie))
  end

  # Ontic updates a file with rows in it while the triggers stand, and they refuse a write without
  # a change. A new file has neither, and an older one may lose the triggers on the way.
  @tag spec: "ontic.platform.sqlite_upgrade"
  test "each later migration runs on a file with rows while the ledger's triggers stand" do
    for mode <- ["custom", "off"] do
      dir = Ontic.TestTmp.dir!("sqlite")
      folder = Path.join(dir, "migrations")
      File.mkdir_p!(folder)
      File.cp!("priv/sqlite/baseline.sql", Path.join(dir, "baseline.sql"))
      add = &File.cp!(&1, Path.join(folder, Path.basename(&1)))

      {before, later} =
        (@ours <> "/*.exs")
        |> Path.wildcard()
        |> Enum.sort()
        |> Enum.split_while(&(Path.basename(&1) < "20270101081326"))

      Enum.each(before, add)
      path = Path.join(dir, "test.db")
      alone = [database: path, pool: DBConnection.ConnectionPool, pool_size: 1]
      {:ok, pid} = Sqlite.start_link([foreign_keys: :off, log: false] ++ alone)
      migrate_standing!(folder)
      agents = fill!(mode)

      for file <- later do
        add.(file)
        migrate_standing!(folder)
      end

      Supervisor.stop(pid)
      SqliteRepo.migrate!(Sqlite, path)
      SqliteRepo.open!(Sqlite, path)

      follows = Sqlite.query!("SELECT slug FROM agents WHERE follows_pick ORDER BY slug").rows
      assert follows == [["made-by-ontic"], ["pm"]]

      assert Sqlite.query!("""
             SELECT domain, harness, model, profile, "off" FROM job_models WHERE job = 'pictures'
             ORDER BY domain
             """).rows ==
               if(mode == "off",
                 do: [["personal", nil, nil, nil, 1], ["work", nil, nil, nil, 1]],
                 else: [["work", "codex", "default", "team", 0]]
               )

      # History names who wrote them, and the next write needs a change of its own.
      written = """
      SELECT DISTINCT c.actor_id FROM change_rows r JOIN changes c ON c.id = r.change_id
      WHERE r.row_id = ? OR (r.table_name = 'job_models' AND c.actor_id = 'image_gen') ORDER BY 1
      """

      assert Sqlite.query!(written, [agents["pm"]]).rows == [
               ["image_gen"],
               ["start_models"],
               ["test"]
             ]

      assert Sqlite.query!("SELECT change_id FROM current_change").rows == [[nil]]
      stop_supervised!(Sqlite)
    end
  end

  # The migrations of `folder`, then the triggers as the release before leaves them: on each
  # audited table there is by now.
  defp migrate_standing!(folder) do
    :global.trans({SqliteRepo, self()}, fn ->
      Ecto.Migrator.run(Sqlite, [folder], :up, all: true, log: false)
    end)

    Triggers.drop!(Sqlite)

    tables =
      List.flatten(Sqlite.query!("SELECT name FROM sqlite_master WHERE type = 'table'").rows)

    for {table, opts} <- Triggers.audited(),
        table in tables,
        do: Triggers.audit!(Sqlite, table, opts)
  end

  # Agents that Ontic made, a PM, one the owner made and one whose model the owner changed, and
  # where pictures are made.
  defp fill!(mode) do
    stamps = %{inserted_at: @now, updated_at: @now}

    agents =
      for {slug, kind, actor, reason, models} <- [
            {"made-by-ontic", "worker_template", "system", nil, ["opus"]},
            {"pm", "chat", "owner", "Made a PM for app", ["opus"]},
            {"made-by-hand", "chat", "owner", nil, ["opus"]},
            {"changed-by-hand", "chat", "system", nil, ["opus", "sonnet"]}
          ],
          into: %{} do
        agent = Ecto.UUID.generate()

        ledgered!(fn ->
          row = %{id: agent, slug: slug, name: slug, kind: kind, version: length(models)}
          Sqlite.insert_all("agents", [Map.merge(stamps, row)])
        end)

        for {model, n} <- Enum.with_index(models, 1) do
          actor = if n == 1, do: actor, else: "owner"
          change = Ecto.UUID.generate(version: 7)
          row = %{id: change, actor_kind: actor, actor_id: "test", reason: reason, at: @now}
          Sqlite.insert_all("changes", [row])

          ledgered!(fn ->
            Sqlite.insert_all("agent_versions", [
              %{
                id: Ecto.UUID.generate(),
                agent_id: agent,
                n: n,
                harness: "claude",
                model: model,
                profile: "team",
                permission: "ask",
                change_id: change,
                inserted_at: @now
              }
            ])
          end)
        end

        {slug, agent}
      end

    ledgered!(fn ->
      mark = %{id: Ecto.UUID.generate(), harness: "codex", profile: "team", domain: "work"}
      Sqlite.insert_all("profile_domains", [Map.merge(stamps, mark)])
      pick = if mode == "custom", do: %{harness: "codex", profile: "team"}, else: %{}
      Sqlite.insert_all("image_gen", [stamps |> Map.merge(pick) |> Map.put(:mode, mode)])
    end)

    agents
  end

  @tag spec: "ontic.platform.sqlite_upgrade"
  test "a migrate with nothing to run changes nothing, and brings back a lost trigger", %{
    path: path
  } do
    SqliteRepo.open!(Sqlite, path)
    all = fn -> Sqlite.query!("SELECT type, name, sql FROM sqlite_master ORDER BY 1, 2").rows end
    first = all.()
    Sqlite.query!("DROP TRIGGER ontic_change_rows_facts_update", [], write: true)
    assert Triggers.missing(Sqlite, ["facts", "nodes"]) == [{"facts", "ontic_change_rows"}]
    stop_supervised!(Sqlite)

    SqliteRepo.migrate!(Sqlite, path)
    SqliteRepo.open!(Sqlite, path)
    assert all.() == first
    assert Triggers.missing(Sqlite, Map.keys(Triggers.audited())) == []
  end

  @tag spec: "ontic.platform.sqlite_upgrade"
  test "a migrate stops when a row points at a missing one, or with foreign keys on", %{
    path: path
  } do
    SqliteRepo.open!(Sqlite, path)

    assert_raise RuntimeError, ~r/foreign keys off/, fn ->
      Ontic.Release.upgrade_sqlite(Sqlite)
    end

    Sqlite.transaction(fn ->
      Sqlite.query!("DROP TABLE thread_groups")
      Sqlite.query!("CREATE TABLE thread_groups (id TEXT PRIMARY KEY)")
    end)

    stop_supervised!(Sqlite)

    {:ok, pid} =
      Sqlite.start_link(
        database: path,
        pool: DBConnection.ConnectionPool,
        foreign_keys: :off,
        log: false
      )

    member = %{
      id: "m",
      group_id: "gone",
      peer: "p",
      peer_key: "k",
      inserted_at: @now,
      updated_at: @now
    }

    Sqlite.insert_all("thread_group_members", [member])
    Supervisor.stop(pid)

    assert_raise RuntimeError, ~r/thread_group_members to thread_groups/, fn ->
      SqliteRepo.migrate!(Sqlite, path)
    end
  end

  @tag spec: "ontic.platform.sqlite_upgrade"
  test "a migrator that would not make the triggers again cannot drop them", %{path: path} do
    SqliteRepo.open!(Sqlite, path)

    assert_raise RuntimeError, ~r/may drop the triggers/, fn ->
      Ecto.Migrator.run(Sqlite, [@ours, @sample], :up, all: true, log: false)
    end

    assert Triggers.missing(Sqlite, Map.keys(Triggers.audited())) == []
  end

  @tag spec: "ontic.platform.sqlite_triggers"
  test "a REPLACE cannot rewrite the ledger or remove an audited row", %{path: path} do
    SqliteRepo.open!(Sqlite, path)
    agent = Ecto.UUID.generate()
    change = insert_agent!(agent)
    replace_change = "INSERT OR REPLACE INTO changes SELECT * FROM changes WHERE id = '#{change}'"

    for {table, sql} <- [
          {"changes", replace_change},
          {"change_rows",
           "INSERT OR REPLACE INTO change_rows SELECT * FROM change_rows WHERE change_id = '#{change}'"},
          {"agents", "INSERT OR REPLACE INTO agents SELECT * FROM agents WHERE id = '#{agent}'"},
          {"look_tokens",
           "UPDATE OR REPLACE look_tokens SET name = 'bubble' WHERE name = 'agent-1'"}
        ] do
      assert_raise Exqlite.Error, ~r/#{table} is append-only, DELETE refused/, fn ->
        ledgered!(fn -> Sqlite.query!(sql) end)
      end
    end

    stop_supervised!(Sqlite)

    # The connection that migrates refuses it too.
    {:ok, pid} =
      Sqlite.start_link(
        database: path,
        pool: DBConnection.ConnectionPool,
        pool_size: 1,
        foreign_keys: :off,
        log: false
      )

    Ontic.Release.upgrade_sqlite(Sqlite, paths: [@ours], log: false)

    assert_raise Exqlite.Error, ~r/changes is append-only, DELETE refused/, fn ->
      Sqlite.query!(replace_change)
    end

    Supervisor.stop(pid)
  end

  @tag spec: "ontic.platform.sqlite_baseline"
  test "a column with a length limit on Postgres keeps it", %{path: path} do
    SqliteRepo.open!(Sqlite, path)

    insert = fn title ->
      run = %{
        id: Ecto.UUID.generate(),
        title: title,
        mode: "parallel",
        inserted_at: @now,
        updated_at: @now
      }

      Sqlite.insert_all("flow_runs", [run])
    end

    # Characters count, not bytes.
    assert {1, _} = insert.(String.duplicate("é", 255))

    assert_raise Exqlite.Error, ~r/flow_runs_title_limit/, fn ->
      insert.(String.duplicate("n", 256))
    end
  end

  @tag spec: "ontic.platform.sqlite_column_types"
  test "each audited boolean and JSON field sits in a column declared as one", %{path: path} do
    schema = schema!(path)

    wrong =
      for module <- Ontic.Ledger.Schema.modules(),
          table = Ontic.Ledger.Schema.table(module),
          is_map_key(Triggers.audited(), table),
          field <- module.__schema__(:fields),
          want = declared(Ecto.Type.type(module.__schema__(:type, field))),
          column = to_string(module.__schema__(:field_source, field)),
          type = elem(schema.tables[table].columns[column], 0),
          type != want,
          do: {table, column, type, want}

    assert wrong == []
  end

  defp declared(:boolean), do: "BOOL"
  defp declared({:array, inner}), do: if(map?(inner), do: "JSON_TEXT_LIST", else: "JSON_TEXT")
  defp declared(type), do: if(map?(type), do: "JSON_TEXT")

  # A field's type may be a module's own, such as an embed's.
  defp map?(:map), do: true
  defp map?({:map, _}), do: true
  defp map?({:parameterized, _} = type), do: map?(Ecto.Type.type(type))
  defp map?(_type), do: false

  @tag skip: only(:postgres)
  @tag spec: "ontic.platform.sqlite_triggers"
  test "the audited list is what the Postgres triggers audit" do
    rows =
      Repo.query!("""
      SELECT c.relname, p.proname, t.tgname, encode(t.tgargs, 'escape')
      FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid JOIN pg_class c ON c.oid = t.tgrelid
      WHERE NOT t.tgisinternal
      """).rows

    refused = for [table, _, "ontic_refuse_update", _] <- rows, do: table

    audited =
      for [table, "ontic_change_rows", _, args] <- rows, into: %{} do
        [key, project_key | exclude] = String.split(args, "\\000", trim: true)

        {table,
         [
           key: key,
           project_key: project_key,
           exclude: exclude,
           refuse_updates: table in refused
         ]}
      end

    defaults = [key: "id", project_key: "project_id", exclude: [], refuse_updates: false]

    ours =
      Map.new(Triggers.audited(), fn {table, opts} ->
        {table, for({key, default} <- defaults, do: {key, Keyword.get(opts, key, default)})}
      end)

    assert ours == audited

    assert Enum.sort(for [table, _, "ontic_append_only", _] <- rows, do: table) ==
             Enum.sort(Triggers.append_only())

    # A new kind of trigger needs a SQLite form too.
    assert rows |> Enum.map(&Enum.at(&1, 1)) |> Enum.uniq() |> Enum.sort() ==
             ~w(ontic_change_rows ontic_fact_counters ontic_former_lead ontic_former_project ontic_notify_change
                ontic_refuse_write ontic_require_change ontic_sync_profile_grants)
  end

  @tag skip: only(:sqlite)
  @tag spec: "ontic.access.req.sqlite_no_owner"
  test "a release migrates and seeds a new file with no password file, then again" do
    dir = Ontic.TestTmp.dir!("release")

    {output, status} =
      System.cmd(
        "mix",
        ~w(run --no-start --no-compile --no-deps-check test/fixtures/sqlite/release_migrate.exs) ++
          [dir],
        # No build lock: see machine/3 in test/ontic/runtime/restart_test.exs.
        env: [{"MIX_ENV", "test"}, {"ONTIC_DB", "sqlite"}, {"MIX_OS_CONCURRENCY_LOCK", "0"}],
        stderr_to_stdout: true
      )

    assert {0, _} = {status, output}
    assert output =~ "Ontic setup code"
    SqliteRepo.open!(Sqlite, Path.join(dir, "ontic.db"))
    assert [[1]] = Sqlite.query!("SELECT count(*) FROM agents WHERE slug = 'triage-pm'").rows
    assert Triggers.missing(Sqlite, Map.keys(Triggers.audited())) == []
  end
end
