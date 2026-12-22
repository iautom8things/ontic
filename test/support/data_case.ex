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
  Sets up the sandbox based on the test tags. A test that is not async
  stops every live session before its sandbox goes, wherever the session
  started (the test, a page's launch, a hold's relaunch), so no session
  outlives its test's sandbox.
  """
  def setup_sandbox(tags) do
    owner = self()
    if tags[:async], do: Ontic.TestEnv.mark_async(owner)
    Ontic.TestEnv.put(Ontic.Settings.Resolve, Ontic.TestEnv.cache_slot())
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Ontic.Repo, shared: not tags[:async])

    on_exit(fn ->
      if tags[:async] do
        stop_sessions_for(owner)
        Ontic.Attention.Store.reset_owner!(owner)
        Ontic.PrWatcher.RateLimit.reset_owner!(owner)
        Ontic.Bw.Store.reset_owner!(owner)
        Ontic.Repos.Catalog.reset_owner!(owner)
        Ontic.HostCatalog.reset_owner!(owner)
      else
        stop_sessions()
        Ontic.PrWatcher.RateLimit.reset_owner!(nil)
        Ontic.HostCatalog.reset!()
      end

      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
    end)
  end

  @doc """
  Clears the baseline committed seeds inside the calling `async: false` test's
  rolled-back sandbox transaction, for the small set of tests that assert on
  an empty database or test `Ontic.Ontology.Seeds.run!/0` from scratch.
  """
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
