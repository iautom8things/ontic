defmodule Ontic.Repo.PoolTest do
  # One writer connection that single writes and transactions queue for, readers
  # that never wait for it, and Oban's unique inserts through both.
  use ExUnit.Case, async: true

  @moduletag :ledger

  import Ecto.Query

  alias Ecto.Adapters.SQL
  alias Exqlite.Sqlite3

  defmodule Repo do
    use Ontic.SqliteRepo
  end

  defmodule Job do
    use Oban.Worker, unique: [keys: [:repo], states: :incomplete, period: :infinity]

    @impl true
    def perform(_job), do: :ok
  end

  defmodule AddOban do
    use Ecto.Migration
    def up, do: Oban.Migration.up()
  end

  setup do
    path =
      Ontic.SqliteRepo.start!(Repo, [
        "CREATE TABLE t (id INTEGER PRIMARY KEY, v INTEGER NOT NULL)",
        "INSERT INTO t (id, v) VALUES (1, 0)"
      ])

    %{path: path}
  end

  defp insert(v), do: Repo.insert_all("t", [%{v: v}])
  defp count, do: Repo.aggregate("t", :count)

  defp par(n, fun),
    do: 1..n |> Enum.map(&Task.async(fn -> fun.(&1) end)) |> Task.await_many(60_000)

  # A transaction that has written and stays open until told to go on.
  defp hold_writer do
    test = self()

    holder =
      Task.async(fn ->
        Repo.transaction(fn ->
          insert(0)
          send(test, :held)
          receive do: (:go_on -> :ok)
        end)
      end)

    assert_receive :held
    holder
  end

  defp release(holder) do
    send(holder.pid, :go_on)
    assert {:ok, :ok} = Task.await(holder)
  end

  defp await_queued(n) do
    %{pid: pool} = Ecto.Adapter.lookup_meta(Repo)

    [writer, _readers] = DBConnection.get_connection_metrics(pool, pool: Ontic.Repo.Pool)

    if writer.checkout_queue_length < n do
      receive do
      after
        5 -> await_queued(n)
      end
    end
  end

  @tag spec: "ontic.platform.sqlite_write_gate"
  test "reads go on while a transaction writes and forty writers wait" do
    holder = hold_writer()

    writers =
      for i <- 1..40 do
        Task.async(fn ->
          if rem(i, 4) == 0, do: Repo.transaction(fn -> insert(i) end), else: insert(i)
        end)
      end

    await_queued(40)

    # The held row is not committed, so no read sees it.
    assert par(40, fn _ -> count() end) == List.duplicate(1, 40)
    assert {:ok, 1} = Repo.transaction(fn -> count() end, write: false)
    refute Enum.any?(writers, &Task.yield(&1, 0))

    release(holder)
    Task.await_many(writers)
    assert count() == 42
  end

  @tag spec: "ontic.platform.sqlite_write_gate"
  test "a thousand transactions from forty processes lose no update" do
    par(40, fn _ ->
      for _ <- 1..25 do
        {:ok, _} =
          Repo.transaction(fn ->
            v = Repo.one!(from t in "t", where: t.id == 1, select: t.v)
            Repo.update_all(from(t in "t", where: t.id == 1), set: [v: v + 1])
          end)
      end
    end)

    assert Repo.one!(from t in "t", where: t.id == 1, select: t.v) == 1000
  end

  @tag spec: "ontic.platform.sqlite_write_gate"
  test "a raw write must say so, and a read-only transaction writes nothing" do
    sql = "INSERT INTO t (v) VALUES (1)"

    assert_raise Exqlite.Error, ~r/attempt to write a readonly database/, fn ->
      Repo.query!(sql)
    end

    assert_raise Exqlite.Error, ~r/attempt to write a readonly database/, fn ->
      Repo.transaction(fn -> insert(1) end, write: false)
    end

    assert count() == 1
    Repo.query!(sql, [], write: true)
    Repo.transaction(fn -> Repo.query!(sql) end)
    assert count() == 3
  end

  @tag spec: "ontic.platform.sqlite_write_gate"
  test "both sides connect again after a disconnect" do
    assert :ok = SQL.disconnect_all(Repo, 0, pool: Ontic.Repo.Pool)
    insert(1)
    assert count() == 2
  end

  @tag spec: "ontic.platform.sqlite_write_gate"
  test "a snapshot taken during a write is whole and holds only what is committed", %{path: path} do
    Repo.insert_all("t", for(v <- 1..5_000, do: %{v: v}))
    holder = hold_writer()
    copy = path <> ".snapshot"

    {:ok, db} = Sqlite3.open(path, mode: :readonly)
    :ok = Sqlite3.execute(db, "VACUUM INTO '#{copy}'")
    :ok = Sqlite3.close(db)
    release(holder)

    {:ok, db} = Sqlite3.open(copy, mode: :readonly)

    for {sql, row} <- [{"PRAGMA integrity_check", ["ok"]}, {"SELECT count(*) FROM t", [5_001]}] do
      {:ok, statement} = Sqlite3.prepare(db, sql)
      assert {:row, ^row} = Sqlite3.step(db, statement)
      :ok = Sqlite3.release(db, statement)
    end

    :ok = Sqlite3.close(db)
  end

  describe "Oban on the wrapped engine" do
    @describetag spec: "ontic.platform.sqlite_unique_jobs"

    setup %{path: path} do
      # The migrator reads and writes on one connection, so it gets its own.
      {:ok, migrator} = Repo.start_link(name: nil, database: path, pool_size: 1, log: false)
      Repo.put_dynamic_repo(migrator)
      :ok = Ecto.Migrator.up(Repo, 1, AddOban, log: false)
      Repo.put_dynamic_repo(Repo)
      Supervisor.stop(migrator)

      oban = Module.concat(__MODULE__, Oban)

      start_supervised!(
        {Oban,
         name: oban,
         repo: Repo,
         engine: Ontic.Oban.LiteEngine,
         prefix: false,
         notifier: Oban.Notifiers.PG,
         peer: Oban.Peers.Isolated,
         queues: false,
         plugins: false,
         testing: :disabled}
      )

      %{oban: oban}
    end

    test "inserts one job however many ask for it at once", %{oban: oban} do
      for round <- 1..20 do
        jobs = par(10, fn _ -> Oban.insert!(oban, Job.new(%{repo: "r#{round}"})) end)

        assert [_one] = Enum.uniq_by(jobs, & &1.id)
        assert Enum.count(jobs, &(not &1.conflict?)) == 1
      end

      assert Repo.aggregate(Oban.Job, :count) == 20
    end

    test "runs a queue and keeps a job inside its caller's transaction", %{oban: oban} do
      assert {:error, :undone} =
               Repo.transaction(fn ->
                 Oban.insert!(oban, Job.new(%{repo: "undone"}))
                 Repo.rollback(:undone)
               end)

      for i <- 1..5, do: Oban.insert!(oban, Job.new(%{repo: "r#{i}"}))

      assert %{success: 5, failure: 0} = Oban.drain_queue(oban, queue: :default)
      assert Repo.all(from j in Oban.Job, distinct: true, select: j.state) == ["completed"]
    end
  end

  @tag spec: "ontic.platform.database_setting"
  test "ONTIC_DB names a database, and each has its own build folder" do
    assert Enum.map([nil, "", "postgres", "sqlite"], &Ontic.MixProject.db/1) ==
             [:postgres, :postgres, :postgres, :sqlite]

    assert_raise Mix.Error, ~r/ONTIC_DB is postgres or sqlite/, fn ->
      Ontic.MixProject.db("mysql")
    end

    assert Ontic.MixProject.build_path(:postgres) == "_build"
    assert Ontic.MixProject.build_path(:sqlite) == "_build/sqlite"
  end
end
