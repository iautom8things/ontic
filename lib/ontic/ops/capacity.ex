defmodule Ontic.Ops.Capacity do
  @moduledoc """
  What this machine can do and how much of it is free
  (ontic.platform.machine_capacity), for choosing where work starts
  (ontic.decision.where_work_starts).

  It reads only while a machine is linked. One machine alone keeps every value
  unknown and starts no command. While linked it reads the CPU and the memory
  every 15 seconds and the disk every minute, and `current/0` answers from an ETS
  table, so no page, start or snapshot waits for a reading. The speed of a core
  comes from one short test (`Ontic.Ops.Capacity.Speed`).

  Every value stands alone. One that cannot be read is nil, which means unknown,
  never zero and never full. `free_cores` counts free cores in units of a fast
  one, so a free slow core adds less than 1.

  Tests start their own with `:read` functions and call `tick/1`.
  """
  use GenServer

  alias Ontic.Ops.Capacity.{Readings, Speed, Weight}

  @interval to_timeout(second: 15)
  @window_ms to_timeout(second: 60)
  # An older sample says nothing about the last minute, as after a sleep.
  @stale_ms to_timeout(second: 90)
  @disk_ms to_timeout(second: 60)
  @speed_ms to_timeout(second: 10)

  @max_cores 65_536
  @max_bytes 2 ** 60
  @max_speed 1.0e9
  @levels %{"normal" => :normal, "warning" => :warning, "critical" => :critical}

  @unknown %{
    cores: nil,
    fast_cores: nil,
    slow_cores: nil,
    cpu_free: nil,
    free_cores: nil,
    speed: nil,
    weight: nil,
    memory_total: nil,
    memory_free: nil,
    memory_stall: nil,
    memory_level: nil,
    disk_free: nil
  }

  @typedoc """
  `cpu_free` is the free share of all cores over the last minute, 0 to 1. `speed`
  is one fast core's, in the units of `Ontic.Ops.Capacity.Speed`, and `weight`
  what the owner set in its place. `memory_stall`
  is the percent of the last minute some task waited for memory (Linux), and
  `memory_level` the pressure macOS names. Sizes are bytes, and `disk_free` is
  that of the disk new worktrees land on.
  """
  @type t :: %{
          cores: pos_integer() | nil,
          fast_cores: non_neg_integer() | nil,
          slow_cores: non_neg_integer() | nil,
          cpu_free: float() | nil,
          free_cores: float() | nil,
          speed: float() | nil,
          weight: Weight.t() | nil,
          memory_total: pos_integer() | nil,
          memory_free: non_neg_integer() | nil,
          memory_stall: float() | nil,
          memory_level: :normal | :warning | :critical | nil,
          disk_free: non_neg_integer() | nil
        }

  @doc "Options: `:name` (also its table's name), `:poll` (false reads only on `tick/1`) and `:read`."
  def start_link(opts \\ []) do
    opts = Keyword.put_new(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: opts[:name])
  end

  @doc "Every value unknown."
  @spec unknown() :: t()
  def unknown, do: @unknown

  @doc "The last readings, all unknown before the first ones and with no linked machine."
  @spec current(atom()) :: t()
  def current(name \\ __MODULE__) do
    case :ets.whereis(name) != :undefined and :ets.lookup(name, :current) do
      [{:current, capacity}] -> capacity
      _none -> @unknown
    end
  end

  @doc """
  `cpu_free` of the minute before the one in `current/1`, so the two share no
  time and one short burst never fills both. Nil when unknown.
  """
  @spec cpu_before(atom()) :: float() | nil
  def cpu_before(name \\ __MODULE__) do
    case :ets.whereis(name) != :undefined and :ets.lookup(name, :cpu_before) do
      [{:cpu_before, free}] -> free
      _none -> nil
    end
  end

  @doc "Reads now and answers the new values."
  @spec tick(GenServer.server()) :: t()
  def tick(server \\ __MODULE__), do: GenServer.call(server, :tick)

  @doc """
  The effective capacity: free cores times the speed of one, or the speed that the
  owner's weight stands for. Nil when either is unknown, so it ranks nobody.
  """
  @spec effective(t()) :: float() | nil
  def effective(%{free_cores: free, speed: speed, weight: weight}) do
    speed = Weight.speed(weight) || speed
    if free && speed, do: free * speed
  end

  ## Between machines

  @doc "What a linked machine reads: the known values alone, or nil with none."
  @spec to_json(t()) :: map() | nil
  def to_json(capacity) do
    known =
      for {key, value} <- capacity, value != nil, into: %{}, do: {Atom.to_string(key), value}

    cond do
      known == %{} -> nil
      capacity.speed -> Map.put(known, "speed_test", Speed.version())
      true -> known
    end
  end

  @doc """
  The values in a linked machine's `json`. An older release sent none, and a value
  that makes no sense is unknown alone. So is a speed from another version of the test.
  """
  @spec from_json(term()) :: t()
  def from_json(%{} = json) do
    cores = integer(json["cores"], 1, @max_cores)
    speed = if json["speed_test"] == Speed.version(), do: number(json["speed"], @max_speed)

    %{
      cores: cores,
      fast_cores: cores && integer(json["fast_cores"], 0, cores),
      slow_cores: cores && integer(json["slow_cores"], 0, cores),
      cpu_free: number(json["cpu_free"], 1),
      free_cores: cores && number(json["free_cores"], cores),
      speed: if(speed != 0.0, do: speed),
      weight: Weight.parse(json["weight"]),
      memory_total: integer(json["memory_total"], 1, @max_bytes),
      memory_free: integer(json["memory_free"], 0, @max_bytes),
      memory_stall: number(json["memory_stall"], 100),
      memory_level: @levels[json["memory_level"]],
      disk_free: integer(json["disk_free"], 0, @max_bytes)
    }
  end

  def from_json(_none), do: @unknown

  defp integer(n, min, max) when is_integer(n) and n >= min and n <= max, do: n
  defp integer(_odd, _min, _max), do: nil

  # JSON carries integers of any size, and one too big for a float raises.
  defp number(n, max) when is_number(n) and n >= 0 and n <= max, do: n / 1
  defp number(_odd, _max), do: nil

  ## The readings

  @impl GenServer
  def init(opts) do
    table = :ets.new(opts[:name], [:named_table, :protected, read_concurrency: true])

    state = %{
      table: table,
      poll?: Keyword.get(opts, :poll, true),
      read: Map.merge(Readings.all(), Map.new(opts[:read] || %{})),
      samples: [],
      frees: [],
      linked?: false,
      kinds: nil,
      disk: {nil, nil},
      speed: nil,
      test: nil
    }

    if state.poll?, do: send(self(), :poll)
    {:ok, state}
  end

  @impl GenServer
  def handle_call(:tick, _from, state) do
    state = refresh(state)
    {:reply, current(state.table), state}
  end

  @impl GenServer
  def handle_info(:poll, state) do
    Process.send_after(self(), :poll, @interval)
    {:noreply, refresh(state)}
  end

  # A test that failed is not tried again before the next boot, so it never repeats.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{test: {ref, _pid2}} = state) do
    speed =
      case reason do
        {:speed, speed} -> speed
        :busy -> nil
        _failed -> :failed
      end

    {:noreply, %{state | test: nil, speed: speed}}
  end

  def handle_info({:stop_test, pid}, %{test: {_ref, pid}} = state) do
    Process.exit(pid, :kill)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp refresh(state) do
    if safely(state.read.linked?) == true do
      state = state |> once() |> Map.put(:linked?, true)
      now = safely(state.read.now) || 0
      state = state |> sample(now) |> disk(now)

      capacity =
        @unknown
        |> Map.merge(cpu(state))
        |> Map.merge(safely(state.read.memory) || %{})
        |> Map.merge(%{
          disk_free: elem(state.disk, 1),
          speed: speed(state.speed),
          weight: safely(state.read.weight)
        })

      state = frees(state, now, capacity.cpu_free)
      :ets.insert(state.table, [{:current, capacity}, {:cpu_before, before(state.frees, now)}])
      test_speed(state, capacity)
    else
      :ets.insert(state.table, [{:current, @unknown}, {:cpu_before, nil}])
      %{state | linked?: false, samples: [], frees: [], disk: {nil, nil}}
    end
  end

  # What does not change while Ontic runs, read when the first machine is linked.
  defp once(%{linked?: true} = state), do: state

  defp once(state) do
    speed = if state.speed in [nil, :failed], do: safely(state.read.known_speed)
    %{state | kinds: safely(state.read.kinds), speed: state.speed || speed}
  end

  defp sample(state, now) do
    case safely(state.read.ticks) do
      [_ | _] = ticks ->
        samples = [{now, ticks} | state.samples]
        {newer, older} = Enum.split_while(samples, fn {at, _ticks} -> now - at < @window_ms end)
        # The youngest one that is a minute old, and what comes after it.
        %{state | samples: newer ++ Enum.take(older, 1)}

      _unknown ->
        %{state | samples: []}
    end
  end

  defp disk(%{disk: {at, _free}} = state, now) when is_integer(at) and now - at < @disk_ms,
    do: state

  defp disk(state, now), do: %{state | disk: {now, safely(state.read.disk)}}

  defp cpu(%{samples: samples, kinds: kinds}) do
    kinds = kinds || %{}
    known = Map.take(kinds, [:cores, :fast_cores, :slow_cores])

    with [{now, new} | _] <- samples,
         {at, old} = List.last(samples),
         true <- now - at >= @window_ms and now - at <= @stale_ms,
         [_ | _] = free <- free(old, new) do
      Map.merge(known, %{
        cores: known[:cores] || length(free),
        cpu_free: round3(Enum.sum(free) / length(free)),
        free_cores: free_cores(free, kinds[:shares])
      })
    else
      _unknown -> known
    end
  end

  # The free shares of the last readings, for `cpu_before/1`.
  defp frees(state, now, free) do
    recent = Enum.filter(state.frees, fn {at, _free} -> now - at <= @stale_ms end)
    %{state | frees: if(free, do: [{now, free} | recent], else: recent)}
  end

  defp before(frees, now),
    do: Enum.find_value(frees, fn {at, free} -> if now - at >= @window_ms, do: free end)

  # The free share of each core between two counts, or nil when they do not fit.
  defp free(old, new) when length(old) == length(new) do
    shares =
      for {{busy1, all1}, {busy2, all2}} <- Enum.zip(old, new) do
        if all2 > all1 and busy2 >= busy1, do: 1 - (busy2 - busy1) / (all2 - all1)
      end

    if Enum.all?(shares, &(&1 != nil and &1 >= 0)), do: shares
  end

  defp free(_old, _new), do: nil

  # With no word about the kinds of core, all count the same.
  defp free_cores(free, nil), do: round3(Enum.sum(free))

  defp free_cores(free, shares) when length(shares) == length(free),
    do: free |> Enum.zip_with(shares, &(&1 * &2)) |> Enum.sum() |> round3()

  defp free_cores(_free, _shares), do: nil

  defp round3(number), do: Float.round(number / 1, 3)

  ## The speed of a core

  defp speed(speed) when is_float(speed), do: speed
  defp speed(_unknown), do: nil

  # Once, in a process of its own, and only while half the CPU is free. The test
  # itself waits while an agent runs a command.
  defp test_speed(%{speed: nil, test: nil} = state, %{cpu_free: free})
       when is_float(free) and free >= 0.5 do
    {pid, ref} = spawn_monitor(fn -> exit(state.read.speed.()) end)
    Process.send_after(self(), {:stop_test, pid}, @speed_ms)
    %{state | test: {ref, pid}}
  end

  defp test_speed(state, _capacity), do: state

  defp safely(read) do
    read.()
  rescue
    _error -> nil
  catch
    _kind, _reason -> nil
  end
end
