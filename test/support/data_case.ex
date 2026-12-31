defmodule Ontic.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.

  You may define functions here to be used as helpers in
  your tests.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use Ontic.DataCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  @db Application.compile_env(:ontic, :db, :postgres)

  using do
    quote do
      alias Ontic.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Ontic.DataCase
    end
  end

  setup tags do
    Ontic.DataCase.setup_sandbox(tags)
    :ok
  end

  @doc """
  For a test of one database's own parts: `@tag skip: only(:postgres)`. A tag to
  exclude would not do, since `--only` with the subsystem's tag runs it again.
  """
  def only(db), do: if(db == @db, do: false, else: "needs a #{db} build")

  @doc """
  `name` with a number of the running test, the same each time the test asks. Two async tests
  that insert the same two unique names in opposite order end in a Postgres deadlock.
  """
  @spec own(String.t()) :: String.t()
  def own(name) do
    n = Process.get({__MODULE__, :own}) || System.unique_integer([:positive])
    Process.put({__MODULE__, :own}, n)
    "#{name} #{n}"
  end

  @doc "Runs `fun` in the calling process on a database of its own, apart from its test's."
  if @db == :sqlite do
    def isolated(fun) do
      Ontic.TestPool.start_owner!(self(), shared: false)
      fun.()
    after
      Ontic.TestPool.stop_owner(self())
    end

    @doc """
    Ends the process `pid`, also in the middle of `isolated/1`, and removes its database. A
    process that a test started ends with the test, and then does no clean-up of its own.
    """
    def end_isolated(pid) do
      stop_process(pid)
      Ontic.TestPool.drop(pid)
    end
  else
    def isolated(fun) do
      :ok = Ecto.Adapters.SQL.Sandbox.checkout(Ontic.Repo)
      fun.()
    after
      Ecto.Adapters.SQL.Sandbox.checkin(Ontic.Repo)
    end

    # The sandbox takes its connection back by itself.
    def end_isolated(pid), do: stop_process(pid)
  end

  defp stop_process(pid) do
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
  end

  @doc "Runs `fun` on the committed seeds, outside the test's sandbox, as an `on_exit` that resets a global."
  if @db == :sqlite do
    def committed(fun), do: isolated(fun)

    defp tables, do: "SELECT name FROM sqlite_schema WHERE type = 'table'"

    defp row_texts(table) do
      for row <- Ontic.Repo.query!(~s(SELECT * FROM "#{table}")).rows,
          do: inspect(row, limit: :infinity, printable_limit: :infinity)
    end
  else
    def committed(fun), do: Ecto.Adapters.SQL.Sandbox.unboxed_run(Ontic.Repo, fun)

    defp tables, do: "SELECT tablename FROM pg_tables WHERE schemaname = 'public'"

    defp row_texts(table),
      do: List.flatten(Ontic.Repo.query!(~s(SELECT t::text FROM "#{table}" t)).rows)
  end

  @doc "Every table's rows as one text, for a test that looks for a text or a write anywhere."
  @spec table_texts() :: %{String.t() => String.t()}
  def table_texts do
    [_ | _] = rows = Ontic.Repo.query!(tables()).rows

    for [table] <- rows,
        into: %{},
        do: {table, table |> row_texts() |> Enum.sort() |> Enum.join("|")}
  end

  @doc """
  Sets up the sandbox based on the test tags. A test that is not async
  stops every live session before its sandbox goes, wherever the session
  started (the test, a page's launch, a hold's relaunch), so no session
  outlives its test's sandbox.
  """
  def setup_sandbox(tags) do
    owner = self()
    if tags[:async], do: Ontic.TestEnv.mark_async(owner)
    Ontic.TestEnv.put(Ontic.Settings.Resolve, Ontic.TestEnv.cache_slot())
    db_owner = start_db!(owner, shared: not (tags[:async] || false))

    on_exit(fn ->
      if tags[:async] do
        stop_sessions_for(owner)
        stop_watchers(&(owner in &1))
        Ontic.Attention.Store.reset_owner!(owner)
        Ontic.PrWatcher.RateLimit.reset_owner!(owner)
        Ontic.Bw.Store.reset_owner!(owner)
        Ontic.Repos.Catalog.reset_owner!(owner)
        Ontic.HostCatalog.reset_owner!(owner)
      else
        stop_sessions()
        stop_watchers(fn _callers -> true end)
        Ontic.PrWatcher.RateLimit.reset_owner!(nil)
        Ontic.HostCatalog.reset!()
      end

      stop_db(db_owner)
      Ontic.TestTmp.remove_dirs(owner)
    end)
  end

  if @db == :sqlite do
    defp start_db!(owner, opts) do
      Ontic.TestPool.start_owner!(owner, opts)
      owner
    end

    defp stop_db(owner), do: Ontic.TestPool.stop_owner(owner)
  else
    defp start_db!(_owner, opts), do: Ecto.Adapters.SQL.Sandbox.start_owner!(Ontic.Repo, opts)
    defp stop_db(pid), do: Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
  end

  @doc """
  Clears the baseline committed seeds inside the calling `async: false` test's
  rolled-back sandbox transaction, for the small set of tests that assert on
  an empty database or test `Ontic.Ontology.Seeds.run!/0` from scratch.
  """
  if @db == :sqlite do
    def truncate_seeds!, do: Ontic.TestPool.empty!(self())
  else
    def truncate_seeds! do
      Ontic.Repo.query!("""
      TRUNCATE TABLE
        pending_items,
        holds,
        sessions,
        turns,
        agents,
        agent_versions,
        projects,
        nodes,
        facts,
        fact_sources,
        sources,
        conflicts,
        kinds,
        link_kinds,
        profile_domains,
        instances
      CASCADE
      """)

      :ok
    end
  end

  @doc """
  Makes a table under the ledger for one test, in either database's types.
  `opts` are those of `Ontic.Ledger.Migration.audit_table/2`.
  """
  if @db == :sqlite do
    @types %{uuid: "TEXT", text: "TEXT", int: "INTEGER", map: "JSON_TEXT", texts: "JSON_TEXT"}

    def probe_table!(table, columns, opts \\ []) do
      create_probe!(table, columns)
      opts = for {key, value} <- opts, do: {key, value |> List.wrap() |> Enum.map(&to_string/1)}
      Ontic.Ledger.Triggers.audit!(Ontic.Repo, table, opts)
    end
  else
    @types %{uuid: "uuid", text: "text", int: "integer", map: "jsonb", texts: "text[]"}

    def probe_table!(table, columns, opts \\ []) do
      create_probe!(table, columns)

      for {up, _down} <- Ontic.Ledger.Migration.audit_sql(table, opts),
          do: Ontic.Repo.query!(up)

      :ok
    end
  end

  defp create_probe!(table, columns) do
    columns = for {name, type} <- [id: :uuid] ++ columns, do: "#{name} #{@types[type]}"

    Ontic.Repo.query!(
      "CREATE TABLE #{table} (#{Enum.join(columns, ", ")}, PRIMARY KEY (id))",
      [],
      write: true
    )
  end

  @doc "Live session pids launched by `owner` (used by async tests)."
  def owned_sessions(owner) when is_pid(owner) do
    Registry.select(Ontic.Runtime.Registry, [
      {{{:test_owner, owner, :_}, :"$1", :_}, [], [:"$1"]}
    ])
    |> Enum.uniq()
  end

  @doc "Stops only the live sessions launched by `owner` (used by async tests)."
  def stop_sessions_for(owner) when is_pid(owner) do
    case owned_sessions(owner) do
      [] ->
        :ok

      pids ->
        for pid <- pids,
            is_pid(pid),
            do: DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)

        stop_sessions_for(owner)
    end
  end

  @doc """
  Stops every live session and returns once each has exited. The stop is
  the supervisor's shutdown, which a session takes between its own steps,
  so it never dies holding the test's connection and writes nothing on the
  way out. A session's end can start another (a queued worker takes the
  slot), so it repeats until none is left.
  """
  def stop_sessions do
    case DynamicSupervisor.which_children(Ontic.Runtime.SessionSupervisor) do
      [] ->
        :ok

      children ->
        for {_, pid, _, _} <- children,
            is_pid(pid),
            do: DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)

        stop_sessions()
    end
  end

  # A watcher ends by itself once its session is gone, but one that still reads would
  # lose the database under it. Each finishes the message it is on, then stops.
  defp stop_watchers(mine?) do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Ontic.Helpers.Watchers),
        is_pid(pid),
        {:dictionary, dictionary} <- [Process.info(pid, :dictionary)],
        mine?.(Keyword.get(dictionary, :"$callers", [])) do
      try do
        GenServer.stop(pid, :shutdown, 5_000)
      catch
        :exit, _already_gone -> :ok
      end
    end
  end

  @doc """
  A helper that transforms changeset errors into a map of messages.

      assert {:error, changeset} = Accounts.create_user(%{password: "short"})
      assert "password is too short" in errors_on(changeset).password
      assert %{password: ["password is too short"]} = errors_on(changeset)

  """
  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
