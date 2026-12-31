defmodule Ontic.Fleet.Pages do
  @moduledoc """
  Reads the newest page of the linked machines' open threads ahead of the
  owner, so a thread there opens with its last messages at once and not after
  a trip to that machine (ontic.web.threads.req.remote_first_page).

  A page is read when a turn of the thread ended, for the 12 most recent open
  threads of each machine, one read at a time, and once when no page of it is
  kept. It is read at most once in 2 minutes: a turn that ends sooner is read
  when they are over, together with those that ended meanwhile. A machine out
  of reach is asked again when its state changes, never on a timer. The pages
  stay in memory (`Ontic.Fleet.Store`) and go when the machine no longer lists
  the thread.
  """
  use GenServer

  alias Ontic.Fleet.{Peer, Remote, Store}

  @most 12
  @settle_ms to_timeout(second: 2)
  @again_ms to_timeout(minute: 2)

  @typedoc "When each thread's last turn had ended as its page was read, and when that was."
  @type reads :: %{{String.t(), String.t()} => {DateTime.t() | nil, integer()}}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(_opts) do
    Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())
    {:ok, %{read: %{}, timer: schedule(), later: nil}}
  end

  @impl GenServer
  def handle_info({:fleet_changed, _name, :load}, state), do: {:noreply, state}

  def handle_info({:fleet_changed, _name, _kind}, %{timer: nil} = state),
    do: {:noreply, %{state | timer: schedule()}}

  def handle_info(:read, state) do
    if state.later, do: Process.cancel_timer(state.later)
    {read, wait} = read(state.read)
    later = wait && Process.send_after(self(), :read, wait)
    {:noreply, %{read: read, timer: nil, later: later}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp schedule, do: Process.send_after(self(), :read, @settle_ms)

  @doc """
  Reads the pages that are due at `now`, monotonic milliseconds. Answers what is read now, and in
  how many milliseconds the next page is due of a thread that was read a moment ago, or nil.
  """
  @spec read(reads(), integer()) :: {reads(), pos_integer() | nil}
  def read(read, now \\ System.monotonic_time(:millisecond)) do
    agents = Remote.agents()
    listed = MapSet.new(agents, &{&1.instance, &1.slug})
    Store.keep_pages(listed)
    read = Map.filter(read, fn {thread, _at} -> thread in listed end)

    recent =
      agents
      |> Enum.filter(&(&1.open and not &1.down))
      |> Enum.group_by(& &1.instance)
      |> Enum.map(fn {_name, agents} ->
        agents
        |> Enum.sort_by(&(&1.last_active_at || &1.created_at), &newer?/2)
        |> Enum.take(@most)
      end)

    waits = for agents <- recent, agent <- agents, ms = wait(agent, read, now), ms > 0, do: ms

    read =
      for agents <- recent, reduce: read do
        read ->
          agents
          |> Enum.filter(&(wait(&1, read, now) == 0))
          |> Enum.reduce_while(read, &read_page(&1, &2, now))
      end

    {read, Enum.min(waits, fn -> nil end)}
  end

  defp newer?(_at, nil), do: true
  defp newer?(nil, _at), do: false
  defp newer?(a, b), do: DateTime.compare(a, b) != :lt

  # In how many milliseconds the thread's page is due, or nil when it is as of its last turn.
  defp wait(%{instance: name, slug: slug} = agent, read, now) do
    ended = ended_at(agent)

    case read do
      %{{^name, ^slug} => {at, _read_at}} when ended in [nil, at] -> nil
      %{{^name, ^slug} => {_at, read_at}} -> max(read_at + @again_ms - now, 0)
      _never -> 0
    end
  end

  # That machine says it only for a thread the owner started or wrote in. Of another one the last
  # activity is the end of a turn while it rests, and the start of one while it works.
  defp ended_at(%{finished_at: %DateTime{} = at}), do: at
  defp ended_at(%{presence: :working}), do: nil
  defp ended_at(agent), do: agent.last_active_at

  # A refused or slow read waits for the end of the thread's next turn.
  defp read_page(%{instance: name, slug: slug} = agent, read, now) do
    seen = Map.put(read, {name, slug}, {ended_at(agent), now})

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
