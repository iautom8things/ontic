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

  test "a row lock is dropped, since the writer is the lock" do
    {:ok, rows} =
      Repo.transaction(fn ->
        Repo.all(from(t in "t", select: t.v, lock: "FOR UPDATE"))
      end)

    assert rows == [0]
    assert {1, _} = Repo.update_all(from(t in "t", lock: "FOR UPDATE"), set: [v: 1])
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
    if queued() < n do
      pause(5)
      await_queued(n)
    end
  end

  defp queued do
    %{pid: pool} = Ecto.Adapter.lookup_meta(Repo)
    [writer, _readers] = DBConnection.get_connection_metrics(pool, pool: Ontic.Repo.Pool)
    writer.checkout_queue_length
  end

  defp pause(ms) do
    receive do
    after
      ms -> :ok
    end
  end

  # Runs `fun` in another process right after this one's next read, and goes on
  # once it is done or waits for the writer.
  defp after_next_read(fun) do
    test = self()
    handler = {__MODULE__, make_ref()}

    :telemetry.attach(
      handler,
      [:ontic, :repo, :pool_test, :repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if self() == test and String.starts_with?(query, "SELECT") do
          :telemetry.detach(handler)
          task = Task.async(fun)
          send(test, {:between, task})
          await_done_or_queued(task)
        end
      end,
      nil
    )
  end

  defp await_done_or_queued(task) do
    if Process.alive?(task.pid) and queued() == 0 do
      pause(1)
      await_done_or_queued(task)
    end
  end

  defp between do
    assert_received {:between, task}
    Task.await(task)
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
  test "each connection has a small cache, whatever the adapter gives" do
    assert %{rows: [[-16_000]]} = Repo.query!("PRAGMA cache_size", [], write: true)

    assert par(5, fn _ -> Repo.query!("PRAGMA cache_size").rows end) ==
             List.duplicate([[-4_000]], 5)
  end

  defmodule Busy do
    use Ontic.SqliteRepo
  end

  @tag spec: "ontic.platform.sqlite_write_gate"
  test "a read waits while the readers are busy and is not refused", %{path: path} do
    start_supervised!(
      {Busy, database: path, pool: Ontic.Repo.Pool, pool_size: 1, queue_interval: 100, log: false}
    )

    read = fn ms -> Busy.checkout(fn -> {Busy.aggregate("t", :count), pause(ms)} end) end
    first = Task.async(fn -> read.(300) end)
    pause(20)

    # The queue would refuse some of them once it stayed full for longer than its interval.
    assert par(8, fn _ -> read.(60) end) == List.duplicate({1, :ok}, 8)
    assert Task.await(first) == {1, :ok}
  end

  @tag spec: "ontic.platform.sqlite_write_gate"
  test "the wait for the writer does not count as run time" do
    holder = hold_writer()
    run = fn -> pause(60) end

    writers = [
      Task.async(fn -> Repo.transaction(fn -> {insert(1), run.()} end, timeout: 100) end),
      Task.async(fn -> Repo.transaction(fn -> {insert(2), run.()} end, timeout: 100) end),
      Task.async(fn -> Repo.insert_all("t", [%{v: 3}], timeout: 100) end)
    ]

    await_queued(3)
    pause(100)
    release(holder)

    assert [{:ok, _}, {:ok, _}, {1, nil}] = Task.await_many(writers)
    assert count() == 5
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

    setup do
      :ok = Ecto.Migrator.up(Repo, 1, AddOban, log: false)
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

    test "cancels only the jobs it read", %{oban: oban} do
      Oban.insert!(oban, Job.new(%{repo: "a"}))
      after_next_read(fn -> Oban.insert!(oban, Job.new(%{repo: "b"})) end)

      assert {:ok, 1} = Oban.cancel_all_jobs(oban, Oban.Job)
      assert %{state: "available"} = between()

      assert Repo.all(from j in Oban.Job, order_by: j.id, select: j.state) ==
               ~w(cancelled available)
    end

    test "deletes no job that a queue claims meanwhile", %{oban: oban} do
      for delete <- [&Oban.delete_job/2, &Oban.delete_all_jobs(&1, where(Oban.Job, id: ^&2.id))] do
        job = Oban.insert!(oban, Job.new(%{repo: "a"}))
        after_next_read(fn -> Repo.update_all(Oban.Job, set: [state: "executing"]) end)
        delete.(oban, job)

        # The claim comes after the delete, so it finds no job.
        assert {0, nil} = between()
        refute Repo.exists?(Oban.Job)
      end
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
