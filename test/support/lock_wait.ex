defmodule Ontic.LockWait do
  @moduledoc """
  Real connections for a test of one writer that waits on another. The SQL
  sandbox shares one connection, so on Postgres each test gets a migrated scratch
  database. A SQLite build's test already has a pool of its own. Its one writer
  stands for every row lock, so there these say a write waits, not on which row.
  """

  import Ontic.RuntimeCase, only: [eventually: 1]

  if Application.compile_env(:ontic, :db, :postgres) == :sqlite do
    def start!, do: Ontic.Repo.get_dynamic_repo()

    def backend, do: nil

    def held?(_rows), do: true

    def waiting(_repo, _holder, fun) do
      owner = self()
      queued = Ontic.TestPool.queued_writers(owner)
      task = Task.async(fun)
      true = eventually(fn -> Ontic.TestPool.queued_writers(owner) > queued end)
      {task, nil}
    end
  else
    alias Ontic.Repo

    @doc "Gives the test the scratch database, and its repo for `waiting/3`."
    def start! do
      config = config("wait_#{System.unique_integer([:positive])}")
      :ok = Repo.__adapter__().storage_up(Keyword.put(config, :template, template!()))
      ExUnit.Callbacks.on_exit(fn -> :ok = Repo.__adapter__().storage_down(config) end)
      repo = ExUnit.Callbacks.start_supervised!({Repo, Keyword.put(config, :name, nil)})
      Repo.put_dynamic_repo(repo)
      repo
    end

    # Migrated and seeded once for all tests of a run, which copy it. Those run one at a time.
    defp template! do
      config = config("wait_template")

      unless :persistent_term.get(__MODULE__, false) do
        # A run that was killed leaves its own.
        _ = Repo.__adapter__().storage_down(config)
        :ok = Repo.__adapter__().storage_up(config)
        ExUnit.after_suite(fn _ -> Repo.__adapter__().storage_down(config) end)
        {:ok, repo} = Repo.start_link(Keyword.put(config, :name, nil))
        before = Repo.put_dynamic_repo(repo)
        Ecto.Migrator.run(Repo, :up, all: true, dynamic_repo: repo, log: false)
        Ontic.Ontology.Seeds.run!()
        Repo.put_dynamic_repo(before)
        # Postgres copies only a database that nobody is connected to.
        :ok = Supervisor.stop(repo)
        :persistent_term.put(__MODULE__, true)
      end

      config[:database]
    end

    defp config(name) do
      database = "#{Repo.config()[:database]}_#{name}"

      # Postgres writes everything to disk before it copies or drops one, which can take a while.
      Keyword.merge(Repo.config(),
        database: database,
        pool: DBConnection.ConnectionPool,
        timeout: 60_000
      )
    end

    @doc "The connection that the caller's transaction holds."
    def backend do
      [[pid]] = Repo.query!("SELECT pg_backend_pid()").rows
      pid
    end

    @doc "Whether another holds a lock on the rows, given what a SKIP LOCKED query found."
    def held?(rows), do: rows == []

    @doc "Runs `fun` in a task and returns `{task, backend}` once `holder` blocks it."
    def waiting(repo, holder, fun) do
      owner = self()

      task =
        Task.async(fn ->
          Repo.put_dynamic_repo(repo)

          Repo.checkout(fn ->
            send(owner, {:backend, backend()})
            fun.()
          end)
        end)

      waiter =
        receive do
          {:backend, pid} -> pid
        after
          5_000 -> raise "the task took no connection"
        end

      true =
        eventually(fn ->
          Repo.query!("SELECT $1::int = ANY(pg_blocking_pids($2))", [holder, waiter]).rows ==
            [[true]]
        end)

      {task, waiter}
    end
  end
end
