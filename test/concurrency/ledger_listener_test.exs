defmodule Ontic.Concurrency.LedgerListenerTest do
  # Ontic.Ledger.Listener outside the SQL sandbox, so changes really commit.
  # The module migrates a scratch database of its own and drops it after, so
  # ontic_test stays as it was and no trigger is ever dropped or disabled.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Look, Repo}
  alias Ontic.Look.{Cache, Token}

  @moduletag :concurrency
  @moduletag timeout: 120_000

  setup_all do
    db = "ontic_gates_#{System.unique_integer([:positive])}"
    admin = start_supervised!({Postgrex, connection(database: "postgres")}, id: :admin)
    Postgrex.query!(admin, ~s(CREATE DATABASE "#{db}"), [])

    on_exit(fn ->
      {:ok, conn} = Postgrex.start_link(connection(database: "postgres"))
      Postgrex.query!(conn, ~s[DROP DATABASE "#{db}" WITH (FORCE)], [])
      GenServer.stop(conn)
      restore_cache()
    end)

    repo =
      start_supervised!(
        {Repo, name: nil, database: db, pool: DBConnection.ConnectionPool, pool_size: 4},
        id: :scratch_repo
      )

    on_exit(fn -> :persistent_term.erase({Ontic.Settings.Resolve, repo}) end)

    [_ | _] = Ecto.Migrator.run(Repo, :up, all: true, dynamic_repo: repo, log: false)

    start_supervised!({Ontic.Ledger.Listener, name: :gates_listener, repo: repo})

    %{db: db, repo: repo}
  end

  setup %{db: db, repo: repo} do
    Repo.put_dynamic_repo(repo)
    Ontic.TestEnv.put(:change_listener, :gates_listener)
    Phoenix.PubSub.subscribe(Ontic.PubSub, "look")
    %{conn: start_supervised!({Postgrex, connection(database: db)})}
  end

  @tag spec: "ontic.platform.versioned_settings"
  test "two tabs race one version and only committed heads reach the cache", %{repo: repo} do
    alias Ontic.Settings
    alias Ontic.Settings.Resolve

    Phoenix.PubSub.subscribe(Ontic.PubSub, "settings")
    parent = self()

    tabs =
      for value <- ["ask", "run_free"] do
        Task.async(fn ->
          Repo.put_dynamic_repo(repo)
          send(parent, {:ready, self()})
          assert_receive :go
          Settings.put(:owner, :workspace, "permission", value, 0)
        end)
      end

    for %{pid: pid} <- tabs, do: assert_receive({:ready, ^pid})
    for tab <- tabs, do: send(tab.pid, :go)
    assert [{:error, {:stale, 1}}, {:ok, {change, revision}}] = Enum.sort(Task.await_many(tabs))
    first = change.id
    assert_receive {:ledger_changed, %{change_id: ^first}}
    assert Resolve.export()["permission"] == revision.values["permission"]
    assert Resolve.committed()["permission"].version == 1

    assert {:error, :cancel} =
             Repo.transaction(fn ->
               assert {:ok, _} = Settings.put(:owner, :workspace, "sandbox", false, 1)
               Repo.rollback(:cancel)
             end)

    assert {:ok, {next, _}} = Settings.put(:owner, :workspace, "sandbox", true, 1)
    # The next committed change fences earlier messages from this listener.
    assert_receive {:ledger_changed, %{project_ids: []} = notice}
    assert notice.change_id == next.id
    assert Resolve.committed()["sandbox"].version == 2

    assert Repo.aggregate(from(r in Settings.Revision, where: r.scope == "workspace"), :count) ==
             2
  end

  @tag spec: "ontic.runtime.session.req.session_records"
  test "the session and its project settings reference commit in one transaction" do
    :ok = Ontic.Ontology.Seeds.run!()
    agent = Ontic.Agents.get("triage-pm")
    version = Ontic.Agents.current_version(agent)

    assert {:ok, {_, revision}} =
             Ontic.Settings.put(:owner, {:project, agent.project_id}, "sandbox", true, 0)

    session =
      Ontic.Runtime.Records.create!(%{
        agent_id: agent.id,
        agent_version_id: version.id,
        kind: :chat,
        harness: version.harness,
        model: version.model,
        profile: version.profile,
        domain: :work,
        project_id: agent.project_id,
        started_at: DateTime.utc_now()
      })

    # xmin identifies the transaction that inserted each row in this unsandboxed database.
    assert %{rows: [[true]]} =
             Repo.query!(
               """
               SELECT s.xmin = r.xmin
               FROM sessions s JOIN session_setting_refs r ON r.session_id = s.id
               WHERE s.id = $1 AND r.revision_id = $2
               """,
               [Ecto.UUID.dump!(session.id), Ecto.UUID.dump!(revision.id)]
             )
  end

  defp connection(overrides) do
    Repo.config()
    |> Keyword.drop([:pool, :pool_size, :name, :database])
    |> Keyword.merge(overrides)
  end

  # The scratch listener filled the shared cache from the scratch database;
  # read ontic_test's look back into it.
  defp restore_cache do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Cache.refresh()
    Ecto.Adapters.SQL.Sandbox.checkin(Repo)
  end

  # A change written on a plain Postgrex connection, as psql or another VM would.
  defp commit_raw(conn, sql_after_change) do
    id = Ecto.UUID.generate()

    {:ok, _} =
      Postgrex.transaction(conn, fn c ->
        Postgrex.query!(
          c,
          "INSERT INTO changes (id, actor_kind, actor_id, reason, at) VALUES ($1, 'system', 'psql', 'from psql', now())",
          [Ecto.UUID.dump!(id)]
        )

        Postgrex.query!(c, "SELECT set_config('ontic.change_id', $1, true)", [id])
        Enum.each(sql_after_change, fn {sql, params} -> Postgrex.query!(c, sql, params) end)
      end)

    id
  end

  # A change the app commits.
  defp commit(sql_after_change) do
    {:ok, {change, _}} =
      Ledger.transact({:system, :gates}, "from the app", fn _change ->
        Enum.each(sql_after_change, fn {sql, params} -> Repo.query!(sql, params) end)
        {:ok, nil}
      end)

    change.id
  end

  @tag spec: "ontic.ledger.broadcast_only_after_commit"
  test "a commit outside the app is not announced; a restarted listener loads it and hears the next",
       %{conn: conn} do
    next = Look.version() + 1

    commit_raw(conn, [
      {"UPDATE look_tokens SET light = 'oklch(0.56 0.09 345)' WHERE name = 'kind-note'", []},
      {"INSERT INTO look_versions (id, n, change_id, who, what, via, diff, inserted_at) " <>
         "VALUES ($1, $2, current_setting('ontic.change_id')::uuid, 'system:psql', 'note', 'psql', '[]', now())",
       [Ecto.UUID.bingenerate(), next]}
    ])

    listener = Process.whereis(:gates_listener)
    :sys.get_state(listener)
    refute match?(%{version: ^next}, Cache.current())

    ref = Process.monitor(listener)
    Process.exit(listener, :kill)
    assert_receive {:DOWN, ^ref, :process, ^listener, :killed}
    assert Ontic.RuntimeCase.eventually(fn -> match?(%{version: ^next}, Cache.current()) end)

    id =
      commit([
        {"UPDATE look_tokens SET light = 'oklch(0.56 0.09 346)' WHERE name = 'kind-note'", []}
      ])

    # The first notice to arrive is the app's, so the raw commit sent none.
    assert_receive {:ledger_changed, notice}
    assert %{change_id: ^id, tables: ["look_tokens"], project_ids: []} = notice
  end

  @tag spec: "ontic.ledger.broadcast_only_after_commit"
  test "a commit that Postgres refuses sends nothing", %{conn: conn} do
    Postgrex.query!(
      conn,
      "CREATE TABLE gates_unique (n int UNIQUE DEFERRABLE INITIALLY DEFERRED)",
      []
    )

    assert_raise Postgrex.Error, ~r/gates_unique/, fn ->
      commit([
        {"UPDATE look_tokens SET light = 'oklch(0.56 0.09 347)' WHERE name = 'kind-note'", []},
        {"INSERT INTO gates_unique VALUES (1), (1)", []}
      ])
    end

    id =
      commit([
        {"UPDATE look_tokens SET light = 'oklch(0.56 0.09 348)' WHERE name = 'kind-note'", []}
      ])

    assert_receive {:ledger_changed, notice}
    assert notice.change_id == id
  end

  @tag spec: "ontic.ledger.broadcast_only_after_commit"
  test "a change over many projects reaches its topics with every table and project",
       %{conn: conn} do
    Postgrex.query!(
      conn,
      "CREATE TABLE gates_probe_facts (id uuid PRIMARY KEY, project_id uuid)",
      []
    )

    for {up, _down} <- Ledger.Migration.audit_sql("gates_probe_facts"),
        do: Postgrex.query!(conn, up, [])

    project_ids = Enum.sort(for _ <- 1..220, do: Ecto.UUID.generate())

    inserts =
      for p <- project_ids do
        {"INSERT INTO gates_probe_facts (id, project_id) VALUES ($1, $2)",
         [Ecto.UUID.bingenerate(), Ecto.UUID.dump!(p)]}
      end

    id =
      commit([
        {"UPDATE look_tokens SET dark = 'oklch(0.75 0.10 310)' WHERE name = 'kind-person'", []}
        | inserts
      ])

    assert_receive {:ledger_changed, %{change_id: ^id} = notice}, 5_000

    assert notice == %{
             change_id: id,
             tables: ["gates_probe_facts", "look_tokens"],
             project_ids: project_ids
           }
  end

  @tag spec: "ontic.ledger.broadcast_only_after_commit"
  test "a change that rolls back is never broadcast" do
    assert {:error, :abandoned} =
             Ledger.transact({:system, :gates}, "abandoned", fn _change ->
               Repo.update_all(from(t in Token, where: t.name == "kind-note"),
                 set: [light: "oklch(0.5 0.1 10)"]
               )

               {:error, :abandoned}
             end)

    refute_receive {:ledger_changed, _notice}, 2_000
    refute_received {:look_changed, _, _, _, _}
  end

  @tag spec: "ontic.look.req.cache_and_broadcast"
  test "a committed look version refreshes the cache and broadcasts once; a rolled-back one does neither" do
    next = Look.version() + 1

    diff = [
      %{"token" => "kind-note", "light" => ["oklch(0.56 0.09 340)", "oklch(0.56 0.09 333)"]}
    ]

    commit([
      {"UPDATE look_tokens SET light = 'oklch(0.56 0.09 333)' WHERE name = 'kind-note'", []},
      {"INSERT INTO look_versions (id, n, change_id, who, what, via, diff, inserted_at) " <>
         "VALUES ($1, $2, current_setting('ontic.change_id')::uuid, 'system:psql', 'warmer note', 'psql', $3, now())",
       [Ecto.UUID.bingenerate(), next, diff]}
    ])

    assert_receive {:look_changed, ^next, "system:psql", "warmer note",
                    %{who: "Ontic", did: "changed the look: warmer note"}},
                   5_000

    assert %{version: ^next, css: css} = Cache.current()
    assert css =~ "--o-kind-note:oklch(0.56 0.09 333);"

    {:error, :rolled_back} =
      Repo.transaction(fn ->
        {:ok, _} =
          Look.set(:owner, [%{token: "kind-note", light: "oklch(0.56 0.09 320)"}], "never", next)

        Repo.rollback(:rolled_back)
      end)

    refute_receive {:look_changed, _, _, _, _}, 2_000
    assert %{version: ^next, css: ^css} = Cache.current()
  end
end
