defmodule Ontic.Ops.HostTelemetry do
  @moduledoc """
  How full this machine is right now and which agents fill it, for the owner to look at
  (ontic.platform.host_telemetry), and how it was in the last 10 minutes
  (ontic.platform.host_history). `Ontic.Ops.Capacity` answers for the scheduler and
  `Ontic.Ops.HostLoad` for the sidebar's gauge, and both go on without this one.

  While a page shows the meters (`watch/3`) it reads every 5 seconds and says what each
  working agent does. Else it reads once every 15 seconds, for the history (`history/1`) and
  for the machines that are linked, and asks no agent anything.

  A page that shows a linked machine's meters watches that machine by its name. Then this
  process asks it every 5 seconds, which makes this machine a viewer there.

  `{:host_telemetry_changed, machine, reading}` goes out on `topic/0` only when a figure on
  the page would change, or when a page looks and a column of the history begins. Every value stands alone, and one that cannot be read is nil.

  A viewer that ends is dropped at once, and one that says nothing for a while is too. Tests
  start their own with `:read` functions and call `tick/1`.
  """
  use GenServer

  alias Ontic.Fleet.Store
  alias Ontic.Ops.{DiskWatch, HostLoad}
  alias Ontic.Ops.HostTelemetry.{History, Readings, Working}

  @viewed_ms to_timeout(second: 5)
  @slot_ms to_timeout(second: History.slot_s())
  # Shares need two readings, so the second comes soon after the first.
  @soon_ms 1_100
  # An older count says nothing about now, as after a sleep.
  @stale_ms to_timeout(second: 30)
  @disk_ms to_timeout(second: 60)
  # A page says every 30 seconds that it still looks, and a linked machine asks every 5.
  @lease_ms to_timeout(second: 75)
  @peer_lease_ms to_timeout(second: 12)
  @call_ms to_timeout(second: 3)

  @max_cores 65_536
  @max_bytes 2 ** 60
  @levels %{"normal" => :normal, "warning" => :warning, "critical" => :critical}

  @unknown %{
    cpu: nil,
    cores: nil,
    fast_cores: nil,
    slow_cores: nil,
    memory_total: nil,
    memory_free: nil,
    memory_app: nil,
    memory_wired: nil,
    memory_compressed: nil,
    memory_cached: nil,
    memory_stall: nil,
    memory_level: nil,
    swap_total: nil,
    swap_used: nil,
    disk_total: nil,
    disk_free: nil,
    working: nil,
    more: 0
  }

  @typedoc """
  `cpu` is the busy share of all cores since the last reading, 0 to 1. Sizes are bytes.
  `memory_stall` is the percent of the last 10 seconds some task waited for memory (Linux),
  and `memory_level` the pressure macOS names. `working` is nil while nobody looks,
  and `more` how many a linked machine left out of it.
  """
  @type t :: %{
          cpu: float() | nil,
          cores: pos_integer() | nil,
          fast_cores: non_neg_integer() | nil,
          slow_cores: non_neg_integer() | nil,
          memory_total: pos_integer() | nil,
          memory_free: non_neg_integer() | nil,
          memory_app: non_neg_integer() | nil,
          memory_wired: non_neg_integer() | nil,
          memory_compressed: non_neg_integer() | nil,
          memory_cached: non_neg_integer() | nil,
          memory_stall: float() | nil,
          memory_level: :normal | :warning | :critical | nil,
          swap_total: non_neg_integer() | nil,
          swap_used: non_neg_integer() | nil,
          disk_total: pos_integer() | nil,
          disk_free: non_neg_integer() | nil,
          working: [Working.t()] | nil,
          more: non_neg_integer()
        }

  @type tone :: :quiet | :ink | :stuck

  @doc "Options: `:name` (also its table's name), `:poll` (false reads only on `tick/1`), `:topic` and `:read`."
  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: opts[:name])
  end

  # Tests of what asks it name their own.
  defp server, do: Ontic.Env.get(__MODULE__, [])[:name] || __MODULE__

  @doc "Every value unknown."
  @spec unknown() :: t()
  def unknown, do: @unknown

  @doc "The topic `{:host_telemetry_changed, machine, reading}` goes out on."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic("host_telemetry")

  @doc "This machine's last reading, all unknown before the first."
  @spec current(atom()) :: t()
  def current(server \\ server()), do: stored(server, :current) || @unknown

  @doc "The last 10 minutes of this machine, newest first."
  @spec history(atom()) :: History.t()
  def history(server \\ server()), do: stored(server, :history) || History.new()

  @doc """
  The last reading of the linked machine `name`: what it answered while somebody looks, else
  what its snapshot says. Nil when it runs an Ontic that reads none.
  """
  @spec linked(String.t(), atom()) :: t() | nil
  def linked(name, server \\ server()) do
    case Store.get(name) do
      %{snapshot: %{"capabilities" => %{"telemetry" => true}} = snapshot} ->
        stored(server, {:linked, name}) || from_json(snapshot["telemetry"])

      _older_or_gone ->
        nil
    end
  end

  @doc """
  The last 10 minutes of the linked machine `name`, while a page here shows it. Empty when it
  runs an Ontic that sends none.
  """
  @spec linked_history(String.t(), atom()) :: History.t()
  def linked_history(name, server \\ server()),
    do: stored(server, {:linked_history, name}) || History.new()

  defp stored(server, key) do
    case :ets.whereis(server) != :undefined and :ets.lookup(server, key) do
      [{^key, reading}] -> reading
      _none -> nil
    end
  end

  @doc """
  Says that `viewer` shows the meters of `machine`, a linked machine's name or `:here`. A
  viewer is `{pid, id}`, and says so again at least every 75 seconds.
  """
  @spec watch(:here | String.t(), {pid(), term()}, GenServer.server()) :: :ok
  def watch(machine, {pid, _id} = viewer, server \\ server()) when is_pid(pid),
    do: GenServer.cast(server, {:watch, machine, viewer})

  @doc "Says that `viewer` shows them no more."
  @spec unwatch({pid(), term()}, GenServer.server()) :: :ok
  def unwatch(viewer, server \\ server()), do: GenServer.cast(server, {:unwatch, viewer})

  @doc "The reading for the linked machine `peer`, which counts as a viewer for the next 12 seconds."
  @spec look(String.t(), atom()) :: t()
  def look(peer, server \\ server()) do
    GenServer.call(server, {:look, peer}, @call_ms)
  catch
    :exit, _slow_or_gone -> current(server)
  end

  @doc "Reads now and answers the new reading."
  @spec tick(GenServer.server()) :: t()
  def tick(server \\ server()), do: GenServer.call(server, :tick)

  ## What it means

  @doc """
  How loud a figure reads: `:quiet` at rest, `:ink` when raised and `:stuck` when work waits
  for it. `band` is the load's (`Ontic.Ops.HostLoad`): a busy CPU alone is no trouble.
  """
  @spec tone(t(), :cpu | :memory | :swap | :disk, atom()) :: tone()
  def tone(reading, part, band \\ :unknown)

  def tone(%{cpu: cpu}, :cpu, band) when is_float(cpu) do
    cond do
      cpu >= 0.9 and band == :hot -> :stuck
      cpu >= 0.7 -> :ink
      true -> :quiet
    end
  end

  def tone(%{memory_total: total, memory_free: free} = reading, :memory, _band)
      when is_integer(total) and is_integer(free) do
    used = 1 - free / total
    %{memory_level: level, memory_stall: stall} = reading

    cond do
      level == :critical or (stall != nil and stall >= 10) -> :stuck
      # With no word on the pressure, how full it is has to do.
      level == nil and stall == nil and used >= 0.95 -> :stuck
      level == :warning or (stall != nil and stall >= 1) or used >= 0.85 -> :ink
      true -> :quiet
    end
  end

  # Full swap alone holds nobody up. Waiting for memory shows on the memory.
  def tone(%{swap_total: total, swap_used: used}, :swap, _band)
      when is_integer(total) and total > 0 and is_integer(used),
      do: if(used / total >= 0.75, do: :ink, else: :quiet)

  # Red from where the low disk notice comes (Ontic.Ops.DiskWatch).
  def tone(%{disk_total: total, disk_free: free}, :disk, _band)
      when is_integer(total) and is_integer(free) do
    cond do
      free < DiskWatch.limit(total) -> :stuck
      free < total / 10 -> :ink
      true -> :quiet
    end
  end

  def tone(_unknown, _part, _band), do: :quiet

  @doc "The loudest of its tones, for the machine as a whole."
  @spec pressure(t(), atom()) :: tone()
  def pressure(reading, band) do
    tones = for part <- [:cpu, :memory, :swap, :disk], do: tone(reading, part, band)
    Enum.find([:stuck, :ink], :quiet, &(&1 in tones))
  end

  ## Between machines

  @doc """
  The known figures for a linked machine, or nil with none. Never who works here: that depends
  on what the link may know, and `OnticWeb.LinkedTelemetry` answers it.
  """
  @spec to_json(t()) :: map() | nil
  def to_json(reading) do
    known =
      for {key, value} <- reading, key not in [:working, :more], value != nil, into: %{} do
        {Atom.to_string(key), value}
      end

    if known != %{}, do: known
  end

  @doc "The figures in a linked machine's `json`. One that makes no sense is unknown alone."
  @spec from_json(term()) :: t()
  def from_json(%{} = json) do
    cores = integer(json["cores"], 1, @max_cores)
    memory = integer(json["memory_total"], 1, @max_bytes)
    swap = integer(json["swap_total"], 0, @max_bytes)
    disk = integer(json["disk_total"], 1, @max_bytes)
    of_memory = &(memory && integer(json[&1], 0, memory))

    %{
      cpu: number(json["cpu"], 1),
      cores: cores,
      fast_cores: cores && integer(json["fast_cores"], 0, cores),
      slow_cores: cores && integer(json["slow_cores"], 0, cores),
      memory_total: memory,
      memory_free: of_memory.("memory_free"),
      memory_app: of_memory.("memory_app"),
      memory_wired: of_memory.("memory_wired"),
      memory_compressed: of_memory.("memory_compressed"),
      memory_cached: of_memory.("memory_cached"),
      memory_stall: number(json["memory_stall"], 100),
      memory_level: @levels[json["memory_level"]],
      swap_total: swap,
      swap_used: swap && integer(json["swap_used"], 0, swap),
      disk_total: disk,
      disk_free: disk && integer(json["disk_free"], 0, disk),
      working: nil,
      more: 0
    }
  end

  def from_json(_none), do: @unknown

  defp integer(n, min, max) when is_integer(n) and n >= min and n <= max, do: n
  defp integer(_odd, _min, _max), do: nil

  # JSON carries integers of any size, and one too big for a float raises.
  defp number(n, max) when is_number(n) and n >= 0 and n <= max, do: n / 1
  defp number(_odd, _max), do: nil

  ## Server

  @impl GenServer
  def init(opts) do
    table = :ets.new(opts[:name], [:named_table, :protected, read_concurrency: true])

    state = %{
      table: table,
      poll?: Keyword.get(opts, :poll, true),
      topic: Keyword.get_lazy(opts, :topic, &topic/0),
      read: Map.merge(reads(), Map.new(opts[:read] || %{})),
      viewers: %{},
      timer: nil,
      at: nil,
      slot: nil,
      trees_at: nil,
      cpu: nil,
      trees: nil,
      kinds: nil,
      disk: nil,
      asked: %{}
    }

    {:ok, arm(state, @soon_ms)}
  end

  defp reads do
    Map.merge(Readings.all(), %{
      load: &HostLoad.current/0,
      ask: &OnticWeb.LinkedTelemetry.read/2
    })
  end

  @impl GenServer
  def handle_call(:tick, _from, state) do
    state = state |> forget() |> refresh()
    {:reply, current(state.table), state}
  end

  def handle_call({:look, peer}, _from, state) do
    state = view(state, :here, {:peer, peer}, @peer_lease_ms)
    {:reply, current(state.table), state}
  end

  @impl GenServer
  def handle_cast({:watch, machine, viewer}, state),
    do: {:noreply, view(state, machine, viewer, @lease_ms)}

  def handle_cast({:unwatch, viewer}, state), do: {:noreply, drop(state, &(&1 == viewer))}

  @impl GenServer
  def handle_info(:poll, state) do
    state = forget(state)
    first? = state.at == nil
    state = refresh(state)
    {:noreply, arm(state, if(first?, do: @soon_ms, else: every_ms(state)))}
  end

  # What a linked machine answered, from the process that asked it.
  def handle_info({:DOWN, ref, :process, _pid, reason}, state)
      when is_map_key(state.asked, ref) do
    {name, asked} = Map.pop!(state.asked, ref)
    state = %{state | asked: asked}

    case reason do
      {:reading, {%{} = reading, history}} ->
        if watched?(state, name), do: heard(state, name, reading, history)

      _no_answer ->
        :ok
    end

    {:noreply, state}
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, state),
    do: {:noreply, drop(state, &match?({^pid, _id}, &1))}

  def handle_info(_message, state), do: {:noreply, state}

  # The first one who looks does not wait for the next round.
  defp view(state, machine, viewer, lease) do
    known? = is_map_key(state.viewers, viewer) and state.viewers[viewer].machine == machine

    ref =
      case {state.viewers[viewer], viewer} do
        {%{ref: ref}, _viewer} -> ref
        {nil, {pid, _id}} when is_pid(pid) -> Process.monitor(pid)
        _peer -> nil
      end

    seen = %{machine: machine, until: state.read.now.() + lease, ref: ref}
    state = put_in(state.viewers[viewer], seen)
    first? = state.at == nil

    cond do
      known? or not state.poll? -> state
      machine == :here and fresh?(state) -> arm(state, @viewed_ms)
      machine == :here -> state |> refresh() |> arm(if(first?, do: @soon_ms, else: @viewed_ms))
      true -> state |> ask(machine) |> arm(@viewed_ms)
    end
  end

  # A reading that nobody looked at names no agent.
  defp fresh?(%{at: at, read: read, table: table}),
    do: at != nil and current(table).working != nil and read.now.() - at < @viewed_ms

  defp drop(state, gone?) do
    {gone, kept} = Map.split_with(state.viewers, fn {viewer, _seen} -> gone?.(viewer) end)
    for {_viewer, %{ref: ref}} <- gone, ref, do: Process.demonitor(ref, [:flush])

    for {_viewer, %{machine: machine}} <- gone,
        machine != :here,
        not Enum.any?(kept, fn {_viewer, seen} -> seen.machine == machine end),
        key <- [:linked, :linked_history],
        do: :ets.delete(state.table, {key, machine})

    %{state | viewers: kept}
  end

  # Who said nothing for too long.
  defp forget(state) do
    now = state.read.now.()
    late = for {viewer, %{until: until}} <- state.viewers, until <= now, do: viewer
    drop(state, &(&1 in late))
  end

  defp watched?(state, machine),
    do: Enum.any?(state.viewers, fn {_viewer, seen} -> seen.machine == machine end)

  defp arm(%{poll?: false} = state, _ms), do: state

  defp arm(state, ms) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :poll, ms)}
  end

  # With nobody there it reads in the middle of each slot of the history, so a timer that comes
  # a little late never leaves a slot out.
  defp every_ms(%{viewers: viewers} = state) when viewers == %{},
    do: @slot_ms + div(@slot_ms, 2) - rem(state.read.clock.(), @slot_ms)

  defp every_ms(_state), do: @viewed_ms

  defp refresh(state) do
    machines = for {_viewer, %{machine: "" <> _ = name}} <- state.viewers, uniq: true, do: name
    state = Enum.reduce(machines, state, &ask(&2, &1))

    slot = History.slot(div(state.read.clock.(), 1000))
    looks? = watched?(state, :here)

    # A page that shows another machine comes by more often than this one needs.
    if looks? or slot != state.slot,
      do: read(%{state | slot: slot}, looks?, slot != state.slot),
      else: state
  end

  defp read(state, looks?, begins?) do
    now = state.read.now.()
    state = %{state | kinds: state.kinds || safely(state.read.kinds) || %{}}
    state = disk(state, now)
    cpu = safely(state.read.cpu)
    {working, trees} = working(state, now, looks?)

    reading =
      @unknown
      |> Map.merge(Map.take(state.kinds, [:cores, :fast_cores, :slow_cores]))
      |> Map.merge(safely(state.read.memory) || %{})
      |> Map.merge(elem(state.disk, 1))
      |> Map.merge(%{cpu: share(state.cpu, cpu && {now, cpu}, now)})

    remember(state, reading, working, now)
    # A page that looks draws a column for each slot, also where no figure moved.
    put(state, :here, %{reading | working: if(looks?, do: working || [])}, looks? and begins?)
    %{state | at: now, trees_at: trees && now, cpu: cpu && {now, cpu}, trees: trees}
  end

  defp remember(state, reading, working, now) do
    load = safely(state.read.load) || %{}
    passed = state.at && now - state.at
    history = History.add(history(state.table), state.slot, reading, working, passed, load)
    :ets.insert(state.table, {:history, history})
  end

  defp disk(%{disk: {at, _sizes}} = state, now) when now - at < @disk_ms, do: state
  defp disk(state, now), do: %{state | disk: {now, safely(state.read.disk) || %{}}}

  # The busy share between two counts.
  defp share({at, {busy1, all1}}, {_now, {busy2, all2}}, now)
       when now - at <= @stale_ms and all2 > all1 and busy2 >= busy1,
       do: min((busy2 - busy1) / (all2 - all1), 1.0)

  defp share(_before, _after, _now), do: nil

  # Without the processes the history knows the total alone.
  defp working(state, now, looks?) do
    trees = safely(state.read.trees)

    passed =
      case state do
        %{trees: %{}, trees_at: at} when is_integer(at) and now - at <= @stale_ms -> now - at
        _first -> nil
      end

    used = Working.used(trees || %{}, passed && state.trees, passed, state.kinds[:cores] || 1)
    {trees && safely(fn -> state.read.name.(used, looks?) end), trees}
  end

  # In a process of its own, since a machine out of reach can take seconds.
  defp ask(state, name) do
    if name in Map.values(state.asked) do
      state
    else
      ask = state.read.ask
      since = state.table |> then(&linked_history(name, &1)) |> History.newest()
      {_pid, ref} = spawn_monitor(fn -> exit({:reading, ask.(name, since)}) end)
      put_in(state.asked[ref], name)
    end
  end

  # An older Ontic sends no history.
  defp heard(state, name, reading, nil), do: put(state, name, reading)

  defp heard(state, name, reading, part) do
    before = linked_history(name, state.table)
    history = History.merge(before, part)
    :ets.insert(state.table, {{:linked_history, name}, history})
    put(state, name, reading, History.newest(history) != History.newest(before))
  end

  defp put(state, machine, reading, tell? \\ false) do
    key = if machine == :here, do: :current, else: {:linked, machine}
    before = stored(state.table, key)
    :ets.insert(state.table, {key, reading})

    if tell? or before == nil or shown(before) != shown(reading),
      do:
        Phoenix.PubSub.broadcast(
          Ontic.PubSub,
          state.topic,
          {:host_telemetry_changed, machine, reading}
        )

    :ok
  end

  # What the page would write: whole percents and tenths of a gigabyte.
  defp shown(reading) do
    parts = for part <- [:cpu, :memory, :swap, :disk], do: tone(reading, part)

    figures =
      for {key, value} <- reading, key not in [:working, :memory_stall], into: %{} do
        {key, rounded(key, value)}
      end

    working =
      for item <- reading.working || [],
          do: %{item | cpu: rounded(:cpu, item.cpu), rss: rounded(:rss, item.rss)}

    {parts, figures, working}
  end

  defp rounded(_key, nil), do: nil
  defp rounded(:cpu, share), do: round(share * 100)
  defp rounded(:rss, bytes), do: round(bytes / 2 ** 24)
  defp rounded(key, n) when key in [:cores, :fast_cores, :slow_cores, :more], do: n
  defp rounded(_key, bytes) when is_integer(bytes), do: round(bytes * 10 / 2 ** 30)
  defp rounded(_key, value), do: value

  defp safely(read) do
    read.()
  rescue
    _error -> nil
  catch
    _kind, _reason -> nil
  end
end
