defmodule Ontic.SqliteRepo do
  @moduledoc """
  A repo on `Ontic.Repo.Pool` with a SQLite file of its own, for tests that run
  beside Postgres. Each test module defines one, so async modules never share:

      defmodule Repo, do: use(Ontic.SqliteRepo)
      setup do: Ontic.SqliteRepo.start!(Repo, ["CREATE TABLE t (id INTEGER)"])
  """

  defmacro __using__(_opts) do
    quote do
      use Ecto.Repo, otp_app: :ontic, adapter: Ecto.Adapters.SQLite3
      defdelegate default_options(operation), to: Ontic.Repo.Pool
      defdelegate prepare_query(operation, query, opts), to: Ontic.Repo.Pool
    end
  end

  @doc "Starts `repo` on a new file under the test's supervisor, runs `statements` and gives the path."
  def start!(repo, statements \\ []) do
    path = open!(repo, Path.join(Ontic.TestTmp.dir!("sqlite"), "test.db"))
    for sql <- statements, do: repo.query!(sql, [], write: true)
    path
  end

  @doc """
  Runs the migrations of `paths` on `repo`'s file as a release does, on a
  connection of their own. The repo must not be running.
  """
  def migrate!(repo, path, paths \\ ["priv/sqlite/migrations"], opts \\ []) do
    alone = [database: path, pool: DBConnection.ConnectionPool, pool_size: 1, foreign_keys: :off]
    {:ok, pid} = repo.start_link([log: false] ++ alone)

    try do
      # Two tests cannot load one migration's module at the same time.
      :global.trans({__MODULE__, self()}, fn ->
        Ontic.Release.upgrade_sqlite(repo, [paths: paths, log: false] ++ opts)
      end)
    after
      Supervisor.stop(pid)
    end
  end

  @doc "Starts `repo` on a new file with the whole schema and gives the path."
  def start_migrated!(repo) do
    path = Path.join(Ontic.TestTmp.dir!("sqlite"), "test.db")
    migrate!(repo, path)
    open!(repo, path)
  end

  @doc "Starts `repo` on the file at `path` under the test's supervisor."
  def open!(repo, path) do
    # Such a test may use no `Ontic.DataCase`, and each keeps 3 MB or more.
    owner = self()
    ExUnit.Callbacks.on_exit(fn -> Ontic.TestTmp.remove_dirs(owner) end)

    ExUnit.Callbacks.start_supervised!(
      {repo, database: path, pool: Ontic.Repo.Pool, pool_size: 5, busy_timeout: 5_000, log: false}
    )

    path
  end
end
