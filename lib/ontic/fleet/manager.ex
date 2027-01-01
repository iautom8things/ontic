defmodule Ontic.Fleet.Manager do
  @moduledoc """
  Keeps one `Ontic.Fleet.Peer` running under `Ontic.Fleet.PeerSupervisor`
  for each enabled peer in `Ontic.Fleet.Store` (ontic.platform.fleet_peer).
  It starts with background work, waits for the store's boot load of
  peers.json, then starts the peers.

  `check_now/1` is what Check now and Retry on /instances run: it reads
  peers.json again, starts and stops peers to match, and has each peer
  read its key again and reconnect at once.
  """
  use GenServer

  require Logger

  alias Ontic.Fleet.{Line, Peer, Store}

  @sup Ontic.Fleet.PeerSupervisor

  @doc false
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(_opts), do: {:ok, nil, {:continue, :sync}}

  @impl GenServer
  def handle_continue(:sync, state) do
    # The store loads peers.json in its own continue, which runs before
    # it answers anything, so this returns once the fleet is loaded.
    _ = :sys.get_state(Store)
    sync()
    {:noreply, state}
  end

  @doc """
  Starts a peer process for each enabled peer in the fleet and stops the
  process of every peer that is gone or switched off.
  """
  @spec sync(GenServer.server()) :: :ok
  def sync(sup \\ @sup) do
    # One can be connected already when its entry is written.
    for %{they_connect: true, name: name} <- Store.list(),
        answers? <- [Line.answers?(name, "reads")],
        answers? != nil,
        do: Store.update(name, &Store.on_line(&1, answers?))

    wanted = for peer <- Store.list(), peer.enabled, into: MapSet.new(), do: peer.name
    running = MapSet.new(Peer.running())
    callers = [self() | Process.get(:"$callers", [])]

    for name <- MapSet.difference(running, wanted),
        pid = Peer.whereis(name),
        do: DynamicSupervisor.terminate_child(sup, pid)

    for name <- MapSet.difference(wanted, running),
        do: DynamicSupervisor.start_child(sup, {Peer, name: name, callers: callers})

    :ok
  end

  @doc """
  The machine `name` opened its event stream here and answers `groups` over it. When this
  machine cannot connect to it, its peer process reads it over that stream from now on
  (`Ontic.Fleet.Transport.Line`). An Ontic that names no group is left as it was.
  """
  @spec line_opened(String.t(), [String.t()]) :: :ok
  def line_opened(name, groups) do
    with %{they_connect: true} <- Store.get(name) do
      Store.update(name, &Store.on_line(&1, "reads" in groups))
      if Peer.retry(name) == :not_running and Process.whereis(__MODULE__) != nil, do: sync()
    end

    :ok
  end

  @doc "Sends the calling process `:links_changed` when the owner changes, adds or removes a link."
  @spec subscribe() :: :ok | {:error, term()}
  def subscribe, do: Phoenix.PubSub.subscribe(Ontic.PubSub, topic())

  defp topic, do: Ontic.Env.test_topic("fleet_links")

  @doc """
  Tells who follows the links (`subscribe/0`), reads peers.json again, matches the running peers to it when the
  manager runs, and has `name` (every peer when nil) read its key again
  and reconnect now.
  """
  @spec check_now(String.t() | nil) :: :ok
  def check_now(name \\ nil) do
    # First, since what follows can wait for a machine, and a socket may have to close.
    :ok = Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), :links_changed)

    case Ontic.Instances.load_peers() do
      {:ok, _peers} -> :ok
      {:error, reason} -> Logger.warning("Could not load peers.json: #{reason}")
    end

    if Process.whereis(__MODULE__), do: sync()

    Enum.each(if(name, do: [name], else: Peer.running()), &Peer.retry/1)
  end
end
