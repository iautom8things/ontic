defmodule Ontic.Snaps do
  @moduledoc """
  What one request leaves for the next while the owner annotates a page
  (ontic.web.shell.req.page_snap_capture,
  ontic.web.shell.req.page_snap_handoff): the ticket that lets headless
  Chromium open a page once, and an annotated snapshot on its way to
  another thread's composer.

  `put/2` keeps a value under a random id for `ttl` milliseconds, and
  `take/1` hands it over once: two takes of one id never both get it. The
  values live in memory, so a restart drops them, and a sweep each minute
  drops the ones nobody took.
  """
  use GenServer

  @sweep_ms to_timeout(minute: 1)

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Keeps `value` for `ttl` milliseconds and returns the id that takes it."
  @spec put(term(), non_neg_integer()) :: String.t()
  def put(value, ttl) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(24), padding: false)
    :ets.insert(__MODULE__, {id, value, now() + ttl})
    id
  end

  @doc "The value under `id`, once; `:error` when it was taken, ran out or never was."
  @spec take(String.t()) :: {:ok, term()} | :error
  def take(id) when is_binary(id) do
    case :ets.take(__MODULE__, id) do
      [{^id, value, until}] -> if now() < until, do: {:ok, value}, else: :error
      [] -> :error
    end
  end

  @impl GenServer
  def init(nil) do
    :ets.new(__MODULE__, [:named_table, :public, write_concurrency: true])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:ok, nil}
  end

  @impl GenServer
  def handle_info(:sweep, state) do
    :ets.select_delete(__MODULE__, [{{:_, :_, :"$1"}, [{:"=<", :"$1", now()}], [true]}])
    Process.send_after(self(), :sweep, @sweep_ms)
    {:noreply, state}
  end

  defp now, do: System.monotonic_time(:millisecond)
end
