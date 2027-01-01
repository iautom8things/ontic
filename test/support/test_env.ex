defmodule Ontic.TestEnv do
  @moduledoc """
  Process-scoped `:ontic` config overrides for async ExUnit tests.

  Entries live in a public ETS table keyed by `{:env, owner_pid, key}` and are
  read by `Ontic.Env.get/2` across `self()` and `:"$callers"`. Child LiveViews,
  tasks, `Ontic.Runtime.Session` processes, `Ontic.Helpers.Watcher` processes,
  and HTTP callbacks carrying a live session id inherit the owning test's
  overrides and Ecto sandbox without leaking across concurrent tests.
  """

  @table :ontic_test_env

  @doc "Creates the shared ETS table once at test suite startup."
  def init do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [
          :named_table,
          :public,
          :set,
          read_concurrency: true,
          write_concurrency: true
        ])

      _table ->
        @table
    end

    :ok
  end

  @doc "A private cache key that stays valid until sandbox teardown finishes."
  def cache_slot do
    ensure_table()
    key = {:cache, self(), make_ref()}

    ExUnit.Callbacks.on_exit(fn ->
      if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, key)
    end)

    {@table, key}
  end

  @doc "Marks the calling test process as async: true (process-scoped overrides & advisory locks)."
  def mark_async(owner \\ self()) when is_pid(owner) do
    ensure_table()
    :ets.insert(@table, {{:async_owner, owner}, true})

    ExUnit.Callbacks.on_exit(fn ->
      if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, {:async_owner, owner})
    end)

    :ok
  end

  @doc """
  Overrides `:ontic` key `key` until the test ends.

  In `async: true` tests this writes only to the process-scoped ETS table read
  by `Ontic.Env`. In `async: false` tests it also updates global application
  env so pre-started singleton GenServers (`Bw.Store`, `Workers.Server`,
  `Repos.Catalog`, `Oban`, etc.) see the override.
  """
  def put(key, value) do
    ensure_table()
    owner = self()
    ets_key = {:env, owner, key}
    previous = lookup_raw(ets_key)
    :ets.insert(@table, {ets_key, {:value, value}})

    if Ontic.Env.async_owner() == nil do
      prev_app = Application.get_env(:ontic, key)
      Application.put_env(:ontic, key, value)

      ExUnit.Callbacks.on_exit(fn ->
        restore_raw(ets_key, previous)

        if prev_app == nil,
          do: Application.delete_env(:ontic, key),
          else: Application.put_env(:ontic, key, prev_app)
      end)
    else
      ExUnit.Callbacks.on_exit(fn ->
        restore_raw(ets_key, previous)
      end)
    end

    :ok
  end

  @doc "As `put/2`, for the process `owner` and what it calls, in a test marked async."
  def put_for(owner, key, value) when is_pid(owner) do
    ensure_table()
    :ets.insert(@table, {{:env, owner, key}, {:value, value}})

    ExUnit.Callbacks.on_exit(fn ->
      if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, {:env, owner, key})
    end)

    :ok
  end

  @doc "Hides `:ontic` key `key` for the calling test process and its `$callers` descendants."
  def delete(key) do
    ensure_table()
    owner = self()
    ets_key = {:env, owner, key}
    previous = lookup_raw(ets_key)
    :ets.insert(@table, {ets_key, :deleted})

    ExUnit.Callbacks.on_exit(fn ->
      restore_raw(ets_key, previous)
    end)

    :ok
  end

  @doc "Notes that the calling process asked for the scratch directory `dir`."
  def own_dir(dir) do
    ensure_table()
    :ets.insert(@table, {{:dir, self(), dir}, true})
    :ok
  end

  @doc "The scratch directories `owner` asked for, which are forgotten."
  def take_dirs(owner) do
    ensure_table()
    dirs = :ets.select(@table, [{{{:dir, owner, :"$1"}, :_}, [], [:"$1"]}])
    :ets.match_delete(@table, {{:dir, owner, :_}, :_})
    dirs
  end

  @doc "Records the `$callers` chain that launched `session_id` so out-of-band callbacks can adopt it."
  def register_session(session_id, callers) when is_binary(session_id) and is_list(callers) do
    ensure_table()
    :ets.insert(@table, {{:session_callers, session_id}, callers})
    :ok
  end

  @doc "Clears the stored `$callers` chain for `session_id`."
  def unregister_session(session_id) when is_binary(session_id) do
    if :ets.whereis(@table) != :undefined do
      :ets.delete(@table, {:session_callers, session_id})
    end

    :ok
  end

  @doc "Adopts the `$callers` chain of `session_id` when running without one (e.g. Bandit requests)."
  def adopt_session(session_id) when is_binary(session_id) do
    if :ets.whereis(@table) != :undefined do
      case :ets.lookup(@table, {:session_callers, session_id}) do
        [{_, callers}] ->
          existing = Process.get(:"$callers", [])
          Process.put(:"$callers", Enum.uniq(existing ++ callers))
          :ok

        [] ->
          :ok
      end
    else
      :ok
    end
  end

  def adopt_session(_), do: :ok

  @doc "Captures `[self() | callers]` for forwarding to a child GenServer or Task."
  def callers do
    [self() | Process.get(:"$callers", [])]
  end

  @doc "Installs forwarded `callers` onto the current process."
  def put_callers(callers) when is_list(callers) and callers != [] do
    Process.put(:"$callers", callers)
    :ok
  end

  def put_callers(_), do: :ok

  defp ensure_table do
    if :ets.whereis(@table) == :undefined, do: init()
  end

  defp lookup_raw(ets_key) do
    case :ets.lookup(@table, ets_key) do
      [{_, val}] -> {:present, val}
      [] -> :absent
    end
  end

  defp restore_raw(ets_key, {:present, val}) do
    if :ets.whereis(@table) != :undefined, do: :ets.insert(@table, {ets_key, val})
  end

  defp restore_raw(ets_key, :absent) do
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, ets_key)
  end
end
