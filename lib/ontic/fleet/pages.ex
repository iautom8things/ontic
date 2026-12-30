defmodule Ontic.Fleet.Pages do
  @moduledoc """
  Reads the newest page of the linked machines' open threads ahead of the
  owner, so a thread there opens with its last messages at once and not after
  a trip to that machine (ontic.web.threads.req.remote_first_page).

  A page is read once each time a thread's last activity moves, for the 12
  most recent open threads of each machine, one read at a time. A thread at
  work is read when it rests, or once when no page of it is kept. A machine
  out of reach is asked again when its state changes, never on a timer. The
  pages stay in memory (`Ontic.Fleet.Store`) and go when the machine no
  longer lists the thread.
  """
  use GenServer

  alias Ontic.Fleet.{Peer, Remote, Store}

  @most 12
  @settle_ms to_timeout(second: 2)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(_opts) do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())
    {:ok, %{read: %{}, timer: schedule()}}
  end

  @impl GenServer
  def handle_info({:fleet_changed, _name, :load}, state), do: {:noreply, state}

  def handle_info({:fleet_changed, _name, _kind}, %{timer: nil} = state),
    do: {:noreply, %{state | timer: schedule()}}

  def handle_info(:read, state), do: {:noreply, %{read: read(state.read), timer: nil}}
  def handle_info(_message, state), do: {:noreply, state}

  defp schedule, do: Process.send_after(self(), :read, @settle_ms)

  @doc """
  Reads the pages that are due. `read` maps each thread, `{machine, slug}`,
  to the activity its page was read at. Answers the new map.
  """
  @spec read(map()) :: map()
  def read(read) do
    agents = Remote.agents()
    listed = MapSet.new(agents, &{&1.instance, &1.slug})
    Store.keep_pages(listed)
    read = Map.filter(read, fn {thread, _at} -> thread in listed end)

    agents
    |> Enum.filter(&(&1.open and not &1.down))
    |> Enum.group_by(& &1.instance)
    |> Enum.reduce(read, fn {_name, agents}, read ->
      agents
      |> Enum.sort_by(&(&1.last_active_at || &1.created_at), &newer?/2)
      |> Enum.take(@most)
      |> Enum.filter(&due?(&1, read))
      |> Enum.reduce_while(read, &read_page/2)
    end)
  end

  defp newer?(_at, nil), do: true
  defp newer?(nil, _at), do: false
  defp newer?(a, b), do: DateTime.compare(a, b) != :lt

  defp due?(%{instance: name, slug: slug} = agent, read) do
    case read do
      %{{^name, ^slug} => at} -> at != agent.last_active_at and agent.presence != :working
      _never -> true
    end
  end

  # A refused or slow read waits for the thread's next activity.
  defp read_page(%{instance: name, slug: slug} = agent, read) do
    seen = Map.put(read, {name, slug}, agent.last_active_at)

    case Remote.get_thread(name, slug) do
      {:ok, page} ->
        Store.put_page(name, slug, page)
        {:cont, seen}

      {:error, :offline} ->
        {:halt, read}

      {:error, _why} ->
        {:cont, seen}
    end
  end
end
