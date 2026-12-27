defmodule Ontic.Ops.CapacityTest do
  # What a machine can do and has free, on made-up machines: scripted readings
  # and hand-driven ticks, so nothing here reads this machine or waits.
  use ExUnit.Case, async: true

  @moduletag :ops

  import Ontic.RuntimeCase, only: [eventually: 2]

  @moduletag spec: "ontic.platform.machine_capacity"

  alias Ontic.Fleet.Remote
  alias Ontic.Ops.Capacity
  alias Ontic.Ops.Capacity.{CpuSup, Readings, Speed}

  @minute 60_000

  # A machine whose readings the test sets. Each core's ticks grow by 100 a second.
  defp machine(values) do
    set =
      start_supervised!(
        {Agent,
         fn ->
           Map.merge(
             %{linked?: true, now: 0, kinds: %{cores: 2}, ticks: [{0, 1}, {0, 1}]}
             |> Map.merge(%{memory: %{}, disk: nil, known_speed: 2.0, speed: :busy, weight: nil}),
             values
           )
         end}
      )

    test = self()

    read =
      for key <- ~w(linked? now kinds ticks memory disk known_speed speed weight)a, into: %{} do
        {key,
         fn ->
           send(test, {:read, key})
           value = Agent.get(set, & &1[key])
           if is_function(value), do: value.(), else: value
         end}
      end

    server =
      start_supervised!({Capacity, name: :"capacity_#{inspect(test)}", poll: false, read: read})

    {server, &Agent.update(set, fn values -> Map.merge(values, &1) end)}
  end

  test "free CPU is that of the last minute, and unknown before one has passed" do
    {server, set} = machine(%{ticks: [{900, 1_000}, {900, 1_000}]})
    assert %{cores: 2, cpu_free: nil, free_cores: nil, speed: 2.0} = Capacity.tick(server)

    set.(%{now: 30_000, ticks: [{3_900, 4_000}, {900, 4_000}]})
    assert %{cpu_free: nil} = Capacity.tick(server)

    # One core was busy the whole minute and one was free.
    set.(%{now: @minute, ticks: [{6_900, 7_000}, {900, 7_000}]})
    assert %{cpu_free: 0.5, free_cores: 1.0} = Capacity.tick(server)

    # The first half of that minute no longer counts.
    set.(%{now: 90_000, ticks: [{6_900, 10_000}, {900, 10_000}]})
    assert %{cpu_free: 0.75, free_cores: 1.5} = Capacity.tick(server)

    # After a sleep the last count is too old to say anything.
    set.(%{now: 90 * @minute, ticks: [{7_000, 11_000}, {900, 11_000}]})
    assert %{cpu_free: nil, free_cores: nil, cores: 2} = Capacity.tick(server)
  end

  test "the reading before shares no time with the last one" do
    {server, set} = machine(%{ticks: [{0, 1_000}]})
    before = fn -> Capacity.cpu_before(:"capacity_#{inspect(self())}") end
    Capacity.tick(server)

    # Busy from the first second to 75, and idle from then on.
    set.(%{now: @minute, ticks: [{6_000, 7_000}]})
    assert %{cpu_free: +0.0} = Capacity.tick(server)
    assert before.() == nil

    set.(%{now: 75_000, ticks: [{7_500, 8_500}]})
    assert %{cpu_free: +0.0} = Capacity.tick(server)
    assert before.() == nil

    set.(%{now: 2 * @minute, ticks: [{7_500, 13_000}]})
    assert %{cpu_free: free} = Capacity.tick(server)
    assert free > 0.5
    assert before.() == 0.0

    # After a sleep, and with no machine linked, there is none.
    set.(%{now: 90 * @minute})
    Capacity.tick(server)
    assert before.() == nil
    set.(%{linked?: false})
    Capacity.tick(server)
    assert before.() == nil
  end

  test "a free slow core adds what it can do beside a fast one" do
    kinds = Readings.by_capacity([1_024, 1_024, 512, 512])
    assert %{cores: 4, fast_cores: 2, slow_cores: 2, shares: [1.0, 1.0, 0.5, 0.5]} = kinds

    {server, set} = machine(%{kinds: kinds, ticks: List.duplicate({0, 1_000}, 4)})
    Capacity.tick(server)
    busy = {1_000, 2_000}
    set.(%{now: @minute, ticks: [busy, {0, 2_000}, busy, {0, 2_000}]})
    assert %{cpu_free: 0.5, free_cores: 1.5} = Capacity.tick(server)

    assert Readings.by_capacity([1_024, 1_024]).slow_cores == 0
    assert Readings.by_capacity([1_024, nil]) == %{cores: 2}
  end

  test "one machine alone reads nothing" do
    {server, set} = machine(%{linked?: false})
    assert Capacity.tick(server) == Capacity.unknown()
    assert_received {:read, :linked?}
    refute_received {:read, _anything_else}
    assert Capacity.to_json(Capacity.current(:"capacity_#{inspect(self())}")) == nil

    set.(%{linked?: true, disk: 7})
    assert %{cores: 2, disk_free: 7} = Capacity.tick(server)
    set.(%{linked?: false})
    assert Capacity.tick(server) == Capacity.unknown()
  end

  test "a reading that fails leaves its own value unknown and no other" do
    memory = %{memory_total: 8, memory_free: 4, memory_stall: nil}

    {server, set} =
      machine(%{
        kinds: fn -> raise "no kinds" end,
        ticks: fn -> exit(:timeout) end,
        disk: fn -> throw(:gone) end,
        memory: memory
      })

    assert Capacity.tick(server) ==
             Map.merge(Capacity.unknown(), Map.put(memory, :speed, 2.0))

    set.(%{linked?: fn -> raise "no list" end})
    assert Capacity.tick(server) == Capacity.unknown()
  end

  test "the speed is tested once, with half the CPU free, and again only when it was put off" do
    {server, set} = machine(%{known_speed: nil, ticks: [{0, 1_000}, {0, 1_000}]})

    at = fn minutes, busy ->
      [{busy, 1_000 + minutes * 6_000}, {busy, 1_000 + minutes * 6_000}]
    end

    Capacity.tick(server)
    refute_received {:read, :speed}

    # Busy: not tested.
    set.(%{now: @minute, ticks: at.(1, 5_000)})
    assert %{speed: nil} = Capacity.tick(server)
    refute_received {:read, :speed}

    # Free, but an agent runs a command.
    set.(%{now: 2 * @minute, ticks: at.(2, 5_000)})
    tested(server)
    assert_received {:read, :speed}

    set.(%{speed: {:speed, 3.0}})
    tested(server)
    assert %{speed: 3.0} = Capacity.tick(server)
    assert_received {:read, :speed}
    refute_received {:read, :speed}
  end

  test "a speed test that crashes is not tried again" do
    {server, set} =
      machine(%{known_speed: nil, ticks: [{0, 1}, {0, 1}], speed: fn -> exit(:kaput) end})

    Capacity.tick(server)
    set.(%{now: @minute, ticks: [{0, 6_000}, {0, 6_000}]})
    tested(server)
    assert_received {:read, :speed}
    assert %{speed: nil, cpu_free: 1.0} = Capacity.tick(server)
    refute_received {:read, :speed}
  end

  # Ticks and waits for the end of the test this tick started.
  defp tested(server) do
    Capacity.tick(server)
    assert eventually(fn -> :sys.get_state(server).test == nil end, 2_000)
  end

  @tag :tmp_dir
  test "a stored speed holds until the hardware changes", %{tmp_dir: dir} do
    opts = [path: Path.join(dir, "speed.json"), hardware: "a", for_ns: 1]
    assert Speed.known(opts) == nil
    assert Speed.test([busy?: fn -> true end] ++ opts) == :busy
    assert Speed.known(opts) == nil

    assert {:speed, speed} = Speed.test([busy?: fn -> false end] ++ opts)
    assert speed > 0
    assert Speed.known(opts) == speed
    assert Speed.known(Keyword.put(opts, :hardware, "b")) == nil

    File.write!(opts[:path], "{")
    assert Speed.known(opts) == nil
  end

  test "a small machine that is almost free has less to give than a large one that is half busy" do
    small = %{Capacity.unknown() | cores: 4, cpu_free: 0.9, free_cores: 3.6, speed: 100.0}
    large = %{Capacity.unknown() | cores: 10, cpu_free: 0.5, free_cores: 5.0, speed: 200.0}
    assert Capacity.effective(small) < Capacity.effective(large)
    # Also with cores that are equally fast.
    assert Capacity.effective(small) < Capacity.effective(%{large | speed: 100.0})

    for missing <- [:free_cores, :speed],
        do: assert(Capacity.effective(Map.put(large, missing, nil)) == nil)

    assert Capacity.effective(%{large | free_cores: 0.0}) == 0.0
  end

  @tag spec: "ontic.platform.machine_weight"
  test "a weight set by hand wins over the measured speed, and makes no core free" do
    machine = %{Capacity.unknown() | cores: 4, free_cores: 2.0, speed: 9_999.0}
    at = &Capacity.effective(%{machine | weight: &1})

    assert at.(nil) == 19_998.0
    assert at.(:light) < at.(:standard) and at.(:standard) < at.(:beefy)
    assert at.(:beefy) < at.(nil)
    assert Capacity.effective(%{machine | speed: nil, weight: :light}) == at.(:light)
    assert Capacity.effective(%{machine | free_cores: nil, weight: :beefy}) == nil
    assert Capacity.effective(%{machine | free_cores: 0.0, weight: :beefy}) == 0.0
  end

  test "a linked machine's values survive JSON, and an older or odd one reads as unknown" do
    peer = &%{snapshot: %{"capacity" => &1}}

    sent = %{
      cores: 10,
      fast_cores: 8,
      slow_cores: 2,
      cpu_free: 0.5,
      free_cores: 4.8,
      speed: 200.0,
      weight: :beefy,
      memory_total: 32,
      memory_free: 0,
      memory_stall: 0.0,
      memory_level: :warning,
      disk_free: 0
    }

    through = &(&1 |> Capacity.to_json() |> Jason.encode!() |> Jason.decode!())
    assert sent |> through.() |> peer.() |> Remote.capacity() == sent

    # What is unknown is not sent, and 0 is not unknown.
    some = %{Capacity.unknown() | cores: 4, disk_free: 0}
    assert through.(some) == %{"cores" => 4, "disk_free" => 0}
    assert some |> through.() |> peer.() |> Remote.capacity() == some

    for none <- [nil, %{}, "fast", [1]],
        do: assert(Remote.capacity(peer.(none)) == Capacity.unknown())

    for older <- [nil, %{snapshot: nil}, %{snapshot: %{"host_load" => %{}}}],
        do: assert(Remote.capacity(older) == Capacity.unknown())

    huge = 10 ** 400

    odd = %{
      "cores" => 4,
      "fast_cores" => 9,
      "cpu_free" => 1.5,
      "free_cores" => huge,
      "speed" => -1,
      "weight" => "huge",
      "memory_free" => huge,
      "memory_stall" => "high",
      "memory_level" => "purple",
      "disk_free" => -5
    }

    assert Remote.capacity(peer.(odd)) == %{Capacity.unknown() | cores: 4}

    other_test = sent |> through.() |> Map.put("speed_test", Speed.version() + 1)
    assert Remote.capacity(peer.(other_test)) == %{sent | speed: nil}
  end

  test "parses what Linux prints" do
    stat =
      "cpu  9 9 9 9 9 9 9 9 0 0\ncpu0 10 5 5 70 10 0 0 0 4 0\ncpu1 0 0 0 9 0 0 0 1 0 0\nintr 5\n"

    assert Readings.parse_stat(stat) == [{20, 100}, {1, 10}]
    assert Readings.parse_stat("intr 5\n") == nil

    info = "MemTotal:       4 kB\nMemFree:   1 kB\nMemAvailable:   2 kB\n"
    assert Readings.parse_meminfo(info) == %{memory_total: 4_096, memory_free: 2_048}
    assert Readings.parse_meminfo("") == %{memory_total: nil, memory_free: nil}

    pressure =
      "some avg10=9.00 avg60=1.25 avg300=0.00 total=5\nfull avg10=0.00 avg60=0.50 avg300=0.00 total=1"

    assert Readings.parse_pressure(pressure) == 1.25
    assert Readings.parse_pressure("") == nil
  end

  test "reads what macOS prints, and a name it does not have is unknown alone" do
    text = """
    hw.optional.arm64: 1
    hw.perflevel0.logicalcpu: 2
    hw.perflevel1.logicalcpu: 1
    sysctl: unknown oid 'hw.perflevel2.logicalcpu'
    """

    values = Readings.parse_sysctl(text)

    # The slowest core has the first number, and counts half.
    assert Readings.by_level(values, 3) ==
             %{cores: 3, fast_cores: 2, slow_cores: 1, shares: [0.5, 1.0, 1.0]}

    assert Readings.by_level(values, 4) == %{cores: 4}
    assert Readings.by_level(Map.delete(values, "hw.optional.arm64"), 3) == %{cores: 3}
    assert Readings.by_level(%{}, 3) == %{cores: 3}

    memory = %{
      "hw.memsize" => 1_000,
      "kern.memorystatus_level" => 40,
      "kern.memorystatus_vm_pressure_level" => 2
    }

    assert Readings.mac_memory(memory) ==
             %{memory_total: 1_000, memory_free: 400, memory_level: :warning}

    assert Readings.mac_memory(%{"hw.memsize" => 1_000}) ==
             %{memory_total: 1_000, memory_free: nil, memory_level: nil}
  end

  test "shares since the last call become counts that only grow", %{test: test} do
    set =
      start_supervised!(
        {Agent, fn -> %{now: 0, util: [{0, 99.0, 1.0, []}, {1, 99.0, 1.0, []}]} end}
      )

    parent = self()

    util = fn ->
      send(parent, :util)
      Agent.get(set, & &1.util)
    end

    opts = [name: :"cpu_#{test}", util: util, now: fn -> Agent.get(set, & &1.now) end]

    ticks = fn now, util ->
      Agent.update(set, fn _ -> %{now: now, util: util} end)
      CpuSup.ticks(opts)
    end

    # The first answer covers the time since the boot and says nothing.
    assert CpuSup.ticks(opts) == [{0, 0}, {0, 0}]
    assert_received :util

    half = [{0, 50.0, 50.0, []}, {1, 0, 100.0, []}]
    assert ticks.(10_000, half) == [{500_000, 1_000_000}, {0, 1_000_000}]
    assert_received :util

    # Asked again a moment later, it does not ask the helper.
    assert ticks.(10_999, half) == [{500_000, 1_000_000}, {0, 1_000_000}]
    refute_received :util

    # The order of the cores counts, not that of the answer.
    assert ticks.(20_000, Enum.reverse(half)) == [{1_000_000, 2_000_000}, {0, 2_000_000}]

    # With nobody asking it ends, and the next question starts it anew.
    pid = GenServer.whereis(opts[:name])
    ref = Process.monitor(pid)
    send(pid, :timeout)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}
    assert CpuSup.ticks(opts) == [{0, 0}, {0, 0}]
    GenServer.stop(opts[:name])

    assert CpuSup.ticks(Keyword.put(opts, :util, fn -> {:error, :timeout} end)) == nil
  end

  test "a container's own memory limit counts, not the host's memory" do
    host = %{memory_total: 100, memory_free: 60}
    assert Readings.within(host, 40, 30) == %{memory_total: 40, memory_free: 10}
    assert Readings.within(host, 40, 45).memory_free == 0
    assert Readings.within(host, nil, nil) == host
    assert Readings.within(host, 1_000, 30) == host
    assert Readings.within(%{}, 40, 30) == %{}
  end

  test "of several disks the fullest one counts" do
    df = """
    Filesystem     1024-blocks     Used Available Capacity Mounted on
    /dev/disk1             100       40        60      40% /
    /dev/disk 2            100       90        10      90% /My work
    """

    assert Readings.parse_df(df) == 10 * 1_024
    assert Readings.parse_df("df: /gone: No such file or directory\n") == nil
  end
end
