Code.require_file("backfill_helper.exs", __DIR__)

defmodule Ontic.Backfill.BackfillMergeTest do
  # Merge passes at once on a real pool, outside the SQL sandbox, on a
  # scratch database this module migrates and drops: each pass holds its own
  # connection, so the run's merge lock and the shared sources row are
  # proven between sessions, not inside one shared sandbox connection.
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]
  import Ontic.BackfillHelper
  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{Ontology, Projects, Repo}
  alias Ontic.Backfill.{Candidate, Merge}
  alias Ontic.Ontology.{Conflict, Fact, FactSource, Node, Source}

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
    end)

    repo =
      start_supervised!(
        {Repo, name: nil, database: db, pool: DBConnection.ConnectionPool, pool_size: 10},
        id: :scratch_repo
      )

    [_ | _] = Ecto.Migrator.run(Repo, :up, all: true, dynamic_repo: repo, log: false)
    Repo.put_dynamic_repo(repo)
    Ontology.Seeds.run!()
    link_kinds!()
    %{repo: repo, db: db}
  end

  defp connection(overrides) do
    Repo.config()
    |> Keyword.drop([:pool, :pool_size, :name, :database])
    |> Keyword.merge(overrides)
  end

  defp merge_task(repo, run) do
    Task.async(fn ->
      Repo.put_dynamic_repo(repo)
      Merge.run(run)
    end)
  end

  @tag spec: "ontic.backfill.merge_upserts"
  @tag spec: "ontic.backfill.scn.concurrent_passes_one_source"
  @tag spec: "ontic.ontology.req.sources_are_pointers"
  test "two merge passes citing one Slack message at once both commit and leave one sources row",
       %{repo: repo} do
    Repo.put_dynamic_repo(repo)
    triage = Projects.get_by_slug("triage")
    {:ok, ops} = Projects.create(:owner, %{name: "Ops", slug: "ops", domain: :work})
    message = %{"channel" => "C07TRIAGE", "ts" => "1795883400.000400"}
    at = ~U[2026-11-27 10:30:00Z]

    runs =
      for {project, predicate, value} <- [
            {triage, "owner", "Zuri Yale"},
            {ops, "blocked_on", "Salesforce sandbox refresh"}
          ] do
        run = run!(project)
        chunk = chunk!(run, :slack, 0, [{"m1", at, message}], status: :done)
        candidate!(chunk, "m1", predicate: predicate, value: value)
        run
      end

    results =
      runs
      |> Task.async_stream(
        fn run ->
          Repo.put_dynamic_repo(repo)
          Merge.run(run)
        end,
        max_concurrency: 2,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.all?(results, &match?({:ok, _}, &1))

    assert [source] =
             Repo.all(
               from s in Source,
                 where:
                   s.kind == :slack_message and
                     fragment("?->>'ts'", s.locator) == "1795883400.000400"
             )

    assert Repo.aggregate(from(fs in FactSource, where: fs.source_id == ^source.id), :count) == 2
  end

  @tag spec: "ontic.backfill.merge_upserts"
  @tag spec: "ontic.backfill.merge_world_time_order"
  test "a second merge of a run waits on the first's lock and commits each candidate once",
       %{repo: repo, db: db} do
    Repo.put_dynamic_repo(repo)
    {:ok, project} = Projects.create(:owner, %{name: "Lock", slug: "lock", domain: :work})
    run = run!(project)

    for {n, at, value} <- [
          {3, ~U[2026-10-22 00:00:00Z], "30 seconds"},
          {40, ~U[2026-11-20 00:00:00Z], "60 seconds"},
          {41, ~U[2026-12-01 00:00:00Z], "90 seconds"}
        ] do
      chunk = chunk!(run, :archive, n, [{uuid(n), at}], status: :done)
      candidate!(chunk, uuid(n), subject: "Case lock", predicate: "poll_interval", value: value)
    end

    # The test's own session takes the run's merge lock first, so both
    # passes must queue on it, each from its own pooled connection.
    {:ok, holder} = Postgrex.start_link(connection(database: db))
    key = "backfill_merge:" <> run.id
    Postgrex.query!(holder, "SELECT pg_advisory_lock(hashtextextended($1, 0))", [key])

    passes = [merge_task(repo, run), merge_task(repo, run)]

    waiting = fn ->
      %{rows: [[n]]} =
        Postgrex.query!(
          holder,
          "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND NOT granted",
          []
        )

      n == 2
    end

    assert eventually(waiting)

    assert Repo.all(from c in Candidate, where: c.run_id == ^run.id, select: c.status) ==
             List.duplicate(:pending, 3)

    Postgrex.query!(holder, "SELECT pg_advisory_unlock(hashtextextended($1, 0))", [key])
    [{:ok, a}, {:ok, b}] = Task.await_many(passes, 30_000)
    GenServer.stop(holder)

    history =
      Repo.all(
        from f in Fact,
          join: n in Node,
          on: n.id == f.subject_id,
          where: n.name_key == "case lock" and f.predicate == "poll_interval",
          order_by: [asc: f.valid_from],
          select: {f.value_text, f.status, f.valid_to}
      )

    assert history == [
             {"30 seconds", :replaced, ~U[2026-11-20 00:00:00.000000Z]},
             {"60 seconds", :replaced, ~U[2026-12-01 00:00:00.000000Z]},
             {"90 seconds", :current, nil}
           ]

    assert Repo.all(from c in Candidate, where: c.run_id == ^run.id, select: c.status) ==
             List.duplicate(:merged, 3)

    assert a.skipped + b.skipped == 0
    assert a.created + a.replaced + b.created + b.replaced == 3
    refute Repo.exists?(Conflict)
  end
end
