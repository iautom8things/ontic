defmodule Ontic.Attention.Store do
  @moduledoc """
  The last read of each polled source home shows: bw, which
  `Ontic.Attention.refresh/1` reads, and mcpd, whose cards
  `Ontic.Mcpd.Poller` reads every 5 seconds and which this store only
  dates (ontic.attention.refresh_cadence). For each it keeps the items
  of the last successful check, when that check ran, and the source's
  state: `:never` before the first check, `:ok`, or `{:failing, message}`
  after a failed one, which keeps the last items and the last successful
  check time, so "checked N min ago" keeps growing while it fails
  (ontic.attention.checked_age). A check that answered in part, as bw does
  when one board fails, keeps what answered with its time and reads
  `{:partial, message}` (ontic.attention.one_board_fails). `since` is when it last began to fail.

  The items live in memory only, in this process's ETS table, never in the
  database (ontic.decision.pointers_not_copies). Any process reads them
  without a call; `Ontic.Attention.refresh/1` writes them. With no store
  running, every source reads as never checked.
  """
  use GenServer

  @table __MODULE__
  @sources [:mcpd, :bw]
  @first_retry 60
  @max_retry 300

  @typedoc "One polled source: its items, the last successful check and its state."
  @type source :: %{
          items: [map()],
          checked_at: DateTime.t() | nil,
          since: DateTime.t() | nil,
          next_retry_at: DateTime.t() | nil,
          retry_seconds: non_neg_integer(),
          status: :never | :ok | {:failing, String.t()} | {:partial, String.t()}
        }

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  if Mix.env() == :test do
    defp store_key(source) do
      case Ontic.Env.async_owner() do
        nil -> source
        owner -> {owner, source}
      end
    end

    @doc false
    def reset_owner!(owner) when is_pid(owner),
      do: GenServer.call(__MODULE__, {:reset_owner, owner})

    @doc "Forgets every source, as before the first check."
    @spec reset() :: :ok
    def reset do
      case Ontic.Env.async_owner() do
        nil -> GenServer.call(__MODULE__, :reset)
        owner -> reset_owner!(owner)
      end
    end
  else
    defp store_key(source), do: source

    @doc "Forgets every source, as before the first check."
    @spec reset() :: :ok
    def reset, do: GenServer.call(__MODULE__, :reset)
  end

  @doc "A source as the last refresh left it."
  @spec get(:mcpd | :bw) :: source()
  def get(source) when source in @sources do
    case :ets.whereis(@table) do
      :undefined ->
        empty()

      table ->
        key = store_key(source)

        case :ets.lookup(table, key) do
          [{^key, value}] -> value
          [] -> empty()
        end
    end
  end

  @doc """
  Records a check of `source` at `now`: `{:ok, items}` replaces the items
  and the check time, `{:error, message}` keeps both and marks it failing,
  and `{:partial, items, message}` replaces both and names what did not
  answer.
  """
  @spec put(
          :mcpd | :bw,
          {:ok, [map()]} | {:partial, [map()], String.t()} | {:error, String.t()},
          DateTime.t()
        ) :: source()
  def put(source, result, now) when source in @sources do
    GenServer.call(__MODULE__, {:put, store_key(source), result, now})
  end

  @doc "Clears a source's automatic retry delay while keeping its last check."
  @spec clear_backoff(:bw) :: :ok
  def clear_backoff(:bw = source) do
    GenServer.call(__MODULE__, {:clear_backoff, store_key(source)})
  end

  defp empty do
    %{
      items: [],
      checked_at: nil,
      since: nil,
      status: :never,
      next_retry_at: nil,
      retry_seconds: 0
    }
  end

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    {:ok, nil}
  end

  @impl GenServer
  def handle_call({:put, key, result, now}, _from, state) do
    before = lookup_key(key)

    value =
      case result do
        {:ok, items} ->
          %{empty() | items: items, checked_at: now, status: :ok}

        {:partial, items, message} ->
          %{
            empty()
            | items: items,
              checked_at: now,
              since: before.since || now,
              status: {:partial, message}
          }

        {:error, message} ->
          retry_seconds =
            before.retry_seconds |> Kernel.*(2) |> max(@first_retry) |> min(@max_retry)

          %{
            before
            | status: {:failing, message},
              since: before.since || now,
              next_retry_at: DateTime.add(now, retry_seconds, :second),
              retry_seconds: retry_seconds
          }
      end

    :ets.insert(@table, {key, value})
    {:reply, value, state}
  end

  def handle_call({:clear_backoff, key}, _from, state) do
    :ets.insert(@table, {key, %{lookup_key(key) | next_retry_at: nil, retry_seconds: 0}})
    {:reply, :ok, state}
  end

  def handle_call({:reset_owner, owner}, _from, state) do
    for source <- @sources, do: :ets.delete(@table, {owner, source})
    {:reply, :ok, state}
  end

  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, state}
  end

  defp lookup_key(key) do
    case :ets.lookup(@table, key) do
      [{^key, value}] -> value
      [] -> empty()
    end
  end
end
