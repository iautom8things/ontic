defmodule Ontic.Ops.HostLoad do
  @moduledoc """
  This machine's CPU load against its cores (ontic.platform.host_load).

  Every 10 seconds it reads the 1, 5 and 15 minute load averages, from
  `/proc/loadavg` on Linux and `sysctl -n vm.loadavg` on macOS under a
  one second deadline. `current/0` answers from an ETS table, so a page never
  waits on a read. A read that fails leaves the loads nil and the band
  `:unknown`.

  The band is the one rule for how busy the CPU is (`band/1`): calm below 2 times the cores,
  warm from there and hot from 3 times, where work waits. The sidebar's gauge and the Machine
  section both read it, so they always agree. A new band stands once two readings in a row say
  so, and it goes to the linked machines as it is.

  `{:host_load_changed, snapshot}` goes out on `topic/0` only when the 1
  minute load moves by a tenth or the band changes. Tests start their own
  with a `:reader` and call `tick/1`; config/test.exs turns the poll off.
  """
  use GenServer

  alias Ontic.Ops.Cmd

  @interval to_timeout(second: 10)
  @timeout to_timeout(second: 1)
  @warm 2.0
  @hot 3.0
  @rank %{calm: 0, warm: 1, hot: 2}

  @type loads :: {float(), float() | nil, float() | nil}
  @type band :: :calm | :warm | :hot | :unknown
  @type t :: %{
          load1: float() | nil,
          load5: float() | nil,
          load15: float() | nil,
          cores: pos_integer(),
          ratio: float() | nil,
          band: band()
        }

  @doc """
  Starts the reader. Options: `:name` (also its table's name), `:poll`
  (false reads only on `tick/1`), `:reader`, `:cores` and `:topic`.
  """
  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: opts[:name])
  end

  @doc "The last reading, with an unknown band before the first one."
  @spec current(atom()) :: t()
  def current(name \\ __MODULE__) do
    case :ets.whereis(name) != :undefined and :ets.lookup(name, :current) do
      [{:current, snapshot}] -> snapshot
      _none -> snapshot(nil, cores())
    end
  end

  @doc "Reads the load now and answers the new snapshot."
  @spec tick(GenServer.server()) :: t()
  def tick(server \\ __MODULE__), do: GenServer.call(server, :tick)

  @doc "The topic `{:host_load_changed, snapshot}` goes out on."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic("host_load")

  @doc "A snapshot from the three load averages, or nil when they are unknown, and the core count."
  @spec snapshot(loads() | nil, pos_integer()) :: t()
  def snapshot(nil, cores),
    do: %{load1: nil, load5: nil, load15: nil, cores: cores, ratio: nil, band: :unknown}

  def snapshot({load1, load5, load15}, cores) do
    ratio = load1 / cores
    %{load1: load1, load5: load5, load15: load15, cores: cores, ratio: ratio, band: band(ratio)}
  end

  @doc "The load against the cores from which a machine is busy, and from which work waits."
  @spec limits() :: {float(), float()}
  def limits, do: {@warm, @hot}

  @doc "What a load against the cores means."
  @spec band(float() | nil) :: band()
  def band(nil), do: :unknown
  def band(ratio) when ratio < @warm, do: :calm
  def band(ratio) when ratio < @hot, do: :warm
  def band(_ratio), do: :hot

  @doc "The snapshot a peer reads (`Ontic.Fleet.Remote.host_load/1`)."
  @spec to_json(t()) :: map()
  def to_json(snapshot) do
    %{
      "load1" => snapshot.load1,
      "load5" => snapshot.load5,
      "load15" => snapshot.load15,
      "cores" => snapshot.cores,
      # "band" was the word of an older rule, red from 1 time the cores.
      "state" => Atom.to_string(snapshot.band)
    }
  end

  @doc "The `snapshot` with the state its machine sent, or as it is for an older Ontic, which sends none."
  @spec put_state(t(), term()) :: t()
  def put_state(%{band: :unknown} = snapshot, _state), do: snapshot
  def put_state(snapshot, state), do: %{snapshot | band: state(state) || snapshot.band}

  @doc "The band that a linked machine names, or nil for no such word."
  @spec state(term()) :: band() | nil
  def state(word), do: Enum.find([:calm, :warm, :hot], &(Atom.to_string(&1) == word))

  @doc """
  The three averages in `text`, as `/proc/loadavg` ("0.42 0.36 0.30 1/512 9")
  or sysctl ("{ 2.04 2.21 2.33 }") prints them, or nil. sysctl writes a decimal
  comma under some locales.
  """
  @spec parse(String.t()) :: loads() | nil
  def parse(text) do
    numbers =
      text
      |> String.replace(",", ".")
      |> String.split([" ", "{", "}", "\n"], trim: true)
      |> Enum.take(3)
      |> Enum.map(&Float.parse/1)

    case numbers do
      [{one, ""}, {five, ""}, {fifteen, ""}] when one >= 0 and five >= 0 and fifteen >= 0 ->
        {one, five, fifteen}

      _other ->
        nil
    end
  end

  @impl GenServer
  def init(opts) do
    table = :ets.new(opts[:name], [:named_table, :protected, read_concurrency: true])
    cores = Keyword.get_lazy(opts, :cores, &cores/0)

    state = %{
      table: table,
      cores: cores,
      reader: Keyword.get(opts, :reader, &read/0),
      topic: Keyword.get_lazy(opts, :topic, &topic/0),
      last: snapshot(nil, cores),
      raw: :unknown
    }

    if Keyword.get(opts, :poll, true), do: send(self(), :poll)
    {:ok, state}
  end

  @impl GenServer
  def handle_call(:tick, _from, state) do
    state = refresh(state)
    {:reply, state.last, state}
  end

  @impl GenServer
  def handle_info(:poll, state) do
    Process.send_after(self(), :poll, @interval)
    {:noreply, refresh(state)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp refresh(%{last: last} = state) do
    %{band: raw} = snapshot = snapshot(safely(state.reader), state.cores)
    snapshot = %{snapshot | band: held(last.band, state.raw, raw)}
    :ets.insert(state.table, {:current, snapshot})

    if shown(snapshot) != shown(last),
      do: Phoenix.PubSub.broadcast(Ontic.PubSub, state.topic, {:host_load_changed, snapshot})

    %{state | last: snapshot, raw: raw}
  end

  # As far as the last two readings agree, so a load near a limit does not flicker.
  defp held(band, raw, now) when is_map_key(@rank, band) and is_map_key(@rank, now) do
    [low, high] = Enum.sort([@rank[raw], @rank[now]])
    rank = @rank[band] |> max(low) |> min(high)
    Enum.find_value(@rank, fn {band, n} -> n == rank && band end)
  end

  defp held(_unknown, _raw, now), do: now

  defp shown(%{load1: nil, band: band}), do: {nil, band}
  defp shown(%{load1: load1, band: band}), do: {Float.round(load1, 1), band}

  defp safely(reader) do
    reader.()
  rescue
    _error -> nil
  catch
    _kind, _reason -> nil
  end

  defp read do
    case :os.type() do
      {:unix, :linux} ->
        with {:ok, text} <- File.read("/proc/loadavg"), do: parse(text), else: (_error -> nil)

      {:unix, :darwin} ->
        case Cmd.run_leaf("/usr/sbin/sysctl", ["-n", "vm.loadavg"], timeout: @timeout) do
          {:ok, {text, 0}} -> parse(text)
          _error -> nil
        end

      _other ->
        nil
    end
  end

  defp cores do
    case :erlang.system_info(:logical_processors_online) do
      n when is_integer(n) and n > 0 -> n
      _unknown -> System.schedulers_online()
    end
  end
end
