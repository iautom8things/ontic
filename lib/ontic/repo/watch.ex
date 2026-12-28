defmodule Ontic.Repo.Watch do
  @gone_after 10_000

  @moduledoc """
  Knows when Ontic's own Postgres does not answer (ontic.platform.database_gone).

  It asks nothing while all is well. The connection pool tells it of each connection that
  opens or closes. Once none has been open for #{div(@gone_after, 1_000)} seconds and one query
  fails too, the database is gone. The first connection that opens brings it back. So a short
  pause says nothing, and neither does a busy pool, whose connections stay open.

  `gone_since/0` reads it without the database. Each change goes out on `topic/0` as
  `{:database, :gone}` or `{:database, :back}`: to the open pages (`OnticWeb.Live.Shell`) and
  over the event streams to the linked machines (`OnticWeb.Peer.ReadController`).

  It starts nothing. A SQLite build has no server that could be gone, and runs none of this.
  """
  use GenServer

  import Ecto.Query, only: [from: 1]

  alias Ontic.Repo

  require Logger

  @key {__MODULE__, :gone_since}

  @doc "The topic of `{:database, :gone | :back}`."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic("database")

  @doc "Since when the database does not answer, or nil."
  @spec gone_since() :: DateTime.t() | nil
  def gone_since, do: Ontic.Env.get(:database_gone, :persistent_term.get(@key, nil))

  @doc """
  Starts the watch. The pool sends to its name, so it starts before the pool. Options:
  `:name`, `:gone_after` in milliseconds, and `:answers?`, a function that asks the database.
  """
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl GenServer
  def init(opts) do
    state = %{
      open: %{},
      since: nil,
      timer: nil,
      gone?: false,
      gone_after: Keyword.get(opts, :gone_after, @gone_after),
      answers?: Keyword.get(opts, :answers?, &answers?/0)
    }

    # Started again after a fault, it has not heard of the connections already open.
    {:ok, wait(state)}
  end

  @impl GenServer
  def handle_info({:connected, pid}, state) do
    open = Map.put_new_lazy(state.open, pid, fn -> Process.monitor(pid) end)
    {:noreply, back(%{state | open: open})}
  end

  def handle_info({:disconnected, pid}, state), do: {:noreply, closed(state, pid)}
  def handle_info({:DOWN, _ref, :process, pid, _why}, state), do: {:noreply, closed(state, pid)}

  def handle_info({:check, ref}, %{timer: {ref, _timer}} = state) do
    state = %{state | timer: nil}

    cond do
      state.open != %{} -> {:noreply, %{state | since: nil}}
      state.answers?.() -> {:noreply, back(state)}
      # A stop may end the database first.
      OnticWeb.Restarting.stopping?() -> {:noreply, state}
      true -> {:noreply, state |> gone() |> wait()}
    end
  end

  def handle_info(_stale, state), do: {:noreply, state}

  defp closed(state, pid) do
    {ref, open} = Map.pop(state.open, pid)
    if ref, do: Process.demonitor(ref, [:flush])
    state = %{state | open: open}
    if ref && open == %{}, do: wait(state), else: state
  end

  defp wait(%{timer: nil} = state) do
    ref = make_ref()
    timer = Process.send_after(self(), {:check, ref}, state.gone_after)
    %{state | timer: {ref, timer}, since: state.since || DateTime.utc_now()}
  end

  defp wait(state), do: state

  defp gone(%{gone?: true} = state), do: state

  defp gone(state) do
    Logger.error("Ontic's database does not answer since #{state.since}")
    :persistent_term.put(@key, state.since)
    tell(:gone)
    %{state | gone?: true}
  end

  defp back(state) do
    with {_ref, timer} <- state.timer, do: Process.cancel_timer(timer)

    # Not from `gone?`: a watch that ended while it was gone left its answer behind.
    if :persistent_term.erase(@key) do
      Logger.info("Ontic's database answers again")
      tell(:back)
    end

    %{state | timer: nil, since: nil, gone?: false}
  end

  defp tell(change), do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:database, change})

  @doc "Asks the database now, and waits for its answer `timeout` milliseconds at most."
  @spec answers?(timeout()) :: boolean()
  def answers?(timeout \\ 2_000) do
    Repo.exists?(from(m in "schema_migrations"), timeout: timeout, log: false)
  rescue
    _error -> false
  catch
    :exit, _reason -> false
  end
end
