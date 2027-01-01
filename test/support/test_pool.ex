defmodule Ontic.TestPool do
  @moduledoc """
  The pool of a SQLite build's tests, in place of the SQL sandbox. Each test has a
  database file of its own behind the pool a release uses, so a write that forgets
  `write: true` fails here too. A process finds its test's pool through
  `$callers`, or uses the one of the running test when that is not async.

  The pool migrates the first file the way a release does, as it starts, so the
  app boots on a migrated database. test/test_helper.exs then adds rows to it and
  keeps copies as templates (`template!/2`), and every later test copies one.
  """

  @behaviour DBConnection.Pool

  alias DBConnection.{ConnectionPool, SensitiveData}
  alias Exqlite.Sqlite3
  alias Ontic.Repo
  alias Ontic.Repo.Pool

  def child_spec(arg),
    do: %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}, type: :supervisor}

  def start_link({module, %SensitiveData{data: opts}}) do
    base = Keyword.fetch!(opts, :database)
    opts |> Keyword.drop([:name]) |> migrate!()

    :ets.new(__MODULE__, [:named_table, :public, read_concurrency: true])
    :ets.insert(__MODULE__, conf: {module, Keyword.drop(opts, [:name, :pool])})
    {:ok, pool} = open(base)
    :ets.insert(__MODULE__, shared: {pool, base})
    {:ok, pool}
  end

  # In a process of its own, so the repo it starts there is no one else's.
  defp migrate!(opts) do
    fn ->
      alone = [name: nil, pool: ConnectionPool, pool_size: 1, foreign_keys: :off, log: false]
      {:ok, repo} = opts |> Keyword.merge(alone) |> Repo.start_link()
      Repo.put_dynamic_repo(repo)
      Ontic.Release.upgrade_sqlite(Repo, log: false)
      Supervisor.stop(repo)
    end
    |> Task.async()
    |> Task.await(:infinity)
  end

  @doc "Runs `fun` on the first database and keeps a copy of the result as a template."
  @spec template!(atom(), (-> term())) :: :ok
  def template!(name, fun) do
    fun.()
    Repo.query!("VACUUM INTO ?", [template(name)], write: true)
    wal!(template(name))
  end

  # A copy that VACUUM makes is not in WAL mode. Each test's writer would then change that while
  # the test reads already, and a reader waits for such a writer and fails as busy after 5 seconds.
  defp wal!(path) do
    {:ok, db} = Sqlite3.open(path)
    :ok = Sqlite3.execute(db, "PRAGMA journal_mode = wal")
    :ok = Sqlite3.close(db)
  end

  @doc "Leaves the first database, so a process with no test behind it is refused from here on."
  @spec seal!() :: :ok
  def seal! do
    :ets.delete(__MODULE__, :shared)
    :ok
  end

  @doc "Gives `owner` a database copied from the seeded template."
  @spec start_owner!(pid(), shared: boolean()) :: :ok
  def start_owner!(owner, shared: shared?) do
    entry = copy!(:seeded)
    :ets.insert(__MODULE__, {owner, entry})
    if shared?, do: :ets.insert(__MODULE__, {:shared, entry})
    :ok
  end

  @doc "Changes the database of `owner`, a test that is not async, for a copy without the seeds."
  @spec empty!(pid()) :: :ok
  def empty!(owner) do
    [{_, old}] = :ets.lookup(__MODULE__, owner)
    entry = copy!(:empty)
    :ets.insert(__MODULE__, [{owner, entry}, {:shared, entry}])
    stop(old)
  end

  @doc "How many processes wait for the writer of `owner`'s database."
  @spec queued_writers(pid()) :: non_neg_integer()
  def queued_writers(owner) do
    [{_, {pool, _path}}] = :ets.lookup(__MODULE__, owner)
    [%{checkout_queue_length: length} | _reader] = Pool.get_connection_metrics(pool)
    length
  end

  @spec stop_owner(pid()) :: :ok
  def stop_owner(owner) do
    [{_, entry}] = :ets.take(__MODULE__, owner)
    :ets.match_delete(__MODULE__, {:shared, entry})
    stop(entry)
  end

  @doc "The same for a process that may have been killed while it had a database."
  @spec drop(pid()) :: :ok
  def drop(owner) do
    with [{_, entry}] <- :ets.take(__MODULE__, owner), do: stop(entry)
    :ok
  end

  defp copy!(template) do
    path = Path.join(Path.dirname(template(template)), "#{System.unique_integer([:positive])}.db")
    File.cp!(template(template), path)
    {:ok, pool} = open(path)
    # A session the test started may still write after the test's process ends.
    Process.unlink(pool)
    {pool, path}
  end

  defp stop({pool, path}) do
    Supervisor.stop(pool)
    for end_ <- ["", "-wal", "-shm"], do: File.rm(path <> end_)
    :ok
  end

  defp template(name), do: Path.join(Path.dirname(Repo.config()[:database]), "#{name}.template")

  defp open(path) do
    [conf: {module, opts}] = :ets.lookup(__MODULE__, :conf)
    Pool.start_link({module, %SensitiveData{data: Keyword.put(opts, :database, path)}})
  end

  @impl DBConnection.Pool
  def checkout(_pool, callers, opts) do
    found =
      Enum.find_value(callers ++ [:shared], fn key ->
        with [{_, {pool, _path}}] <- :ets.lookup(__MODULE__, key), do: pool, else: (_ -> nil)
      end)

    if found,
      do: Pool.checkout(found, callers, opts),
      else:
        {:error, DBConnection.OwnershipError.exception("no test owns #{inspect(hd(callers))}")}
  end

  @impl DBConnection.Pool
  def disconnect_all(pool, interval, opts), do: Pool.disconnect_all(pool, interval, opts)

  @impl DBConnection.Pool
  def get_connection_metrics(pool), do: Pool.get_connection_metrics(pool)
end
