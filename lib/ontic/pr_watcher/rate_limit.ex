defmodule Ontic.PrWatcher.RateLimit do
  @moduledoc """
  Supervised ETS store for per-account GitHub GraphQL rate-limit telemetry.

  Follows `Ontic.Attention.Store`: a protected named table with
  `read_concurrency: true` keyed by `{async_owner, account}`, supporting direct
  lock-free ETS reads and GenServer-serialized writes with zero database writes,
  zero `:persistent_term` GC overhead, and full per-owner isolation in `async: true`
  tests.
  """
  use GenServer

  @table __MODULE__

  @type entry :: %{
          remaining: integer(),
          limit: integer(),
          cost: integer(),
          reset_at: DateTime.t() | nil,
          updated_at: DateTime.t(),
          batched_prs: non_neg_integer(),
          unique_prs: non_neg_integer()
        }

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Every account's latest recorded GitHub GraphQL rate-limit snapshot."
  @spec all() :: %{String.t() => entry()}
  def all do
    case :ets.whereis(@table) do
      :undefined ->
        %{}

      table ->
        owner = Ontic.Env.async_owner()

        table
        |> :ets.match_object({{owner, :_}, :_})
        |> Map.new(fn {{^owner, account}, entry} -> {account, entry} end)
    end
  end

  @doc "The latest recorded GitHub GraphQL rate-limit snapshot for `account`, or nil."
  @spec get(String.t()) :: entry() | nil
  def get(account) when is_binary(account) do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      table ->
        key = {Ontic.Env.async_owner(), account}

        case :ets.lookup(table, key) do
          [{^key, entry}] -> entry
          [] -> nil
        end
    end
  end

  @doc "Records `entry` as the latest rate-limit snapshot for `account`."
  @spec put(String.t(), entry()) :: :ok
  def put(account, %{} = entry) when is_binary(account) do
    if :ets.whereis(@table) != :undefined do
      GenServer.call(__MODULE__, {:put, {Ontic.Env.async_owner(), account}, entry})
    else
      :ok
    end
  end

  @doc "Clears all recorded rate-limit snapshots for `owner` (an async test PID or nil)."
  @spec reset_owner!(pid() | nil) :: :ok
  def reset_owner!(owner) when is_pid(owner) or is_nil(owner) do
    if :ets.whereis(@table) != :undefined do
      GenServer.call(__MODULE__, {:reset_owner, owner})
    else
      :ok
    end
  end

  @doc "Clears all recorded rate-limit snapshots for the current test owner."
  @spec reset_for_test() :: :ok
  def reset_for_test do
    reset_owner!(Ontic.Env.async_owner())
  end

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    {:ok, nil}
  end

  @impl GenServer
  def handle_call({:put, key, entry}, _from, state) do
    :ets.insert(@table, {key, entry})
    {:reply, :ok, state}
  end

  def handle_call({:reset_owner, owner}, _from, state) do
    :ets.match_delete(@table, {{owner, :_}, :_})
    {:reply, :ok, state}
  end
end
