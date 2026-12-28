defmodule Ontic.Repo.Watch do
  @gone_after 10_000
  @start_after 30_000
  @again_after 10 * 60_000

  @moduledoc """
  Knows when Ontic's own Postgres does not answer (ontic.platform.database_gone).

  It asks nothing while all is well. The connection pool tells it of each connection that
  opens or closes. Once none has been open for #{div(@gone_after, 1_000)} seconds and one query
  fails too, the database is gone. The first connection that opens brings it back. So a short
  pause says nothing, and neither does a busy pool, whose connections stay open.

  `gone_since/0` reads it without the database. Each change goes out on `topic/0` as
  `{:database, :gone}` or `{:database, :back}`: to the open pages (`OnticWeb.Live.Shell`) and
  over the event streams to the linked machines (`OnticWeb.Peer.ReadController`).

  Once it is gone for #{div(@start_after, 1_000)} more seconds, `Ontic.Repo.StartAgain` tries to start the managed
  Postgres, once and never in a loop. When that fails, or when the database goes again within
  #{div(@again_after, 60_000)} minutes of such a start, Ontic leaves it and `needs_hand?/0` is true. The owner gets one
  report on Home when Ontic started it again.

  A SQLite build has no server that could be gone, and runs none of this.
  """
  # Longer than a start takes, so a stop never leaves one half done behind (`terminate/2`).
  use GenServer, shutdown: 70_000

  import Ecto.Query, only: [from: 1]

  alias Ontic.{Ledger, Pending, Repo, Stamp}
  alias Ontic.Repo.StartAgain

  require Logger

  @key {__MODULE__, :gone_since}
  @hand {__MODULE__, :needs_hand}

  @doc "The topic of `{:database, :gone | :back}`."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic("database")

  @doc "Since when the database does not answer, or nil."
  @spec gone_since() :: DateTime.t() | nil
  def gone_since, do: Ontic.Env.get(:database_gone, :persistent_term.get(@key, nil))

  @doc "Whether the database is gone and Ontic will not bring it back itself."
  @spec needs_hand?() :: boolean()
  def needs_hand?, do: Ontic.Env.get(:database_hand, :persistent_term.get(@hand, false))

  @doc """
  Starts the watch. The pool sends to its name, so it starts before the pool. Options:
  `:name`, `:gone_after`, `:start_after` and `:again_after` in milliseconds, and the functions
  `:answers?`, `:ours?`, `:start` and `:report`.
  """
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %{
      open: %{},
      since: nil,
      timer: nil,
      gone?: false,
      gone_after: Keyword.get(opts, :gone_after, @gone_after),
      answers?: Keyword.get(opts, :answers?, &answers?/0),
      # The one start of this outage: nil, its timer, its process or how it went.
      start: nil,
      started_at: nil,
      start_after: Keyword.get(opts, :start_after, @start_after),
      again_after: Keyword.get(opts, :again_after, @again_after),
      ours?: Keyword.get(opts, :ours?, &StartAgain.ours?/0),
      run: Keyword.get_lazy(opts, :start, &start/0),
      report: Keyword.get(opts, :report, &report/2)
    }

    # Started again after a fault, it has not heard of the connections already open.
    {:ok, wait(state)}
  end

  @impl GenServer
  def handle_info({:connected, pid}, state) do
    open = Map.put_new_lazy(state.open, pid, fn -> Process.monitor(pid) end)
    {:noreply, back(%{state | open: open})}
  end

  def handle_info({:start, ref}, %{start: {:waits, ref}} = state) do
    if state.open == %{} and not OnticWeb.Restarting.stopping?() do
      run = state.run
      {pid, monitor} = spawn_monitor(fn -> exit({:start, run.()}) end)
      runs = {:runs, pid, monitor, state.since}
      {:noreply, %{state | start: runs, started_at: DateTime.utc_now()}}
    else
      {:noreply, %{state | start: nil}}
    end
  end

  def handle_info(
        {:DOWN, monitor, :process, _pid, why},
        %{start: {:runs, _, monitor, since}} = state
      ) do
    case why do
      {:start, :ok} ->
        Logger.warning("Ontic started its database again")
        state.report.(since, state.started_at)
        # The pool connects by itself. Should it not, nothing else is tried.
        ref = make_ref()
        if state.gone?, do: Process.send_after(self(), {:hand, ref}, state.start_after)
        {:noreply, %{state | start: {:done, ref}}}

      {:start, {:error, why}} ->
        {:noreply, hand(%{state | start: nil}, why)}

      crashed ->
        {:noreply, hand(%{state | start: nil}, inspect(crashed))}
    end
  end

  def handle_info({:hand, ref}, %{start: {:done, ref}} = state),
    do: {:noreply, hand(state, "it runs and does not answer")}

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

  # bin/ontic stops Postgres after this Ontic ended. A start that still runs ends first, so
  # that it finds the server.
  @impl GenServer
  def terminate(_reason, %{start: {:runs, _pid, monitor, _since}}) do
    receive do: ({:DOWN, ^monitor, :process, _, _} -> :ok)
  end

  def terminate(_reason, _state), do: :ok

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
    plan(%{state | gone?: true})
  end

  # One start for each outage, and none for a database that went again so soon.
  defp plan(state) do
    cond do
      not state.ours?.() ->
        state

      soon?(state) ->
        hand(state, "it went again soon after Ontic started it")

      true ->
        ref = make_ref()
        Process.send_after(self(), {:start, ref}, state.start_after)
        %{state | start: {:waits, ref}}
    end
  end

  defp soon?(%{started_at: nil}), do: false

  # Counted to the end of the last connection, not to now, which is later.
  defp soon?(%{started_at: at} = state),
    do: DateTime.diff(state.since, at, :millisecond) < state.again_after

  defp start do
    launcher = StartAgain.launcher()
    fn -> StartAgain.run(launcher: launcher) end
  end

  defp hand(%{gone?: false} = state, _why), do: state

  defp hand(state, why) do
    Logger.error("Ontic does not start its database again: #{why}")
    :persistent_term.put(@hand, true)
    tell(:gone)
    state
  end

  defp back(state) do
    with {_ref, timer} <- state.timer, do: Process.cancel_timer(timer)

    # Not from `gone?`: a watch that ended while it was gone left its answer behind.
    :persistent_term.erase(@hand)

    if :persistent_term.erase(@key) do
      Logger.info("Ontic's database answers again")
      tell(:back)
    end

    # A start that runs is let end. It may have been what brought the database back.
    start = if match?({:runs, _, _, _}, state.start), do: state.start
    %{state | timer: nil, since: nil, gone?: false, start: start}
  end

  defp tell(change), do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:database, change})

  # In a process of its own, since the pool may still be connecting.
  defp report(since, at) do
    Task.Supervisor.start_child(Ontic.Repo.ReadTasks, fn ->
      if wait_for_answer(30) do
        {:ok, _} =
          Ledger.transact({:system, :runtime}, "Ontic started its database again", fn _change ->
            {:ok,
             Pending.open!({:system, :runtime}, %{
               kind: :report,
               summary:
                 "Ontic's database ended at #{Stamp.clock(since)}. Ontic started it again at " <>
                   "#{Stamp.clock(at)}. What agents tried to save in between may be missing.",
               refs: %{
                 "about" => "database_started",
                 "since" => DateTime.to_iso8601(since),
                 "at" => DateTime.to_iso8601(at)
               }
             })}
          end)
      end
    end)
  end

  defp wait_for_answer(0), do: false

  defp wait_for_answer(tries) do
    answers?() || (Process.sleep(1_000) && wait_for_answer(tries - 1))
  end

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
