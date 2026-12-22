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

  alias Ontic.Fleet.{Peer, Store}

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
  Reads peers.json again, matches the running peers to it when the
  manager runs, and has `name` (every peer when nil) read its key again
  and reconnect now.
  """
  @spec check_now(String.t() | nil) :: :ok
  def check_now(name \\ nil) do
    case Ontic.Instances.load_peers() do
      {:ok, _peers} -> :ok
      {:error, reason} -> Logger.warning("Could not load peers.json: #{reason}")
    end

    if Process.whereis(__MODULE__), do: sync()

    Enum.each(if(name, do: [name], else: Peer.running()), &Peer.retry/1)
  end
end
