defmodule Ontic.Ops.HostTelemetryTest do
  # How full a machine is, on made-up machines: scripted readings and hand-driven
  # ticks, but for the one test that reads the machine it runs on.
  use ExUnit.Case, async: true

  @moduletag :ops
  @moduletag spec: "ontic.platform.host_telemetry"

  alias Ontic.Ops.HostTelemetry
  alias Ontic.Ops.HostTelemetry.{History, Readings, Working}

  @gib 2 ** 30

  defp machine(values) do
    set =
      start_supervised!(
        {Agent,
         fn ->
           Map.merge(
             %{
               now: 0,
               load: %{ratio: 0.2, band: :calm},
               kinds: %{cores: 2},
               cpu: {0, 1},
               memory: %{},
               disk: %{}
             }
             |> Map.merge(%{trees: %{}, ask: nil}),
             values
           )
         end}
      )

    test = self()

    read =
      for key <- ~w(now load kinds cpu memory disk trees)a, into: %{} do
        {key,
         fn ->
           if key != :now, do: send(test, {:read, key})
           Agent.get(set, & &1[key])
         end}
      end

    named = fn used, doing? ->
      for {id, cpu, rss} <- used do
        doing = if doing?, do: "Thinking"
        %{session_id: id, name: "Agent #{id}", doing: doing, cpu: cpu, rss: rss, domain: :work}
      end
    end

    ask = fn name, since ->
      send(test, {:asked, name, since})
      Agent.get(set, & &1.ask)
    end

    topic = "host_telemetry:#{inspect(test)}"
    Phoenix.PubSub.subscribe(Ontic.PubSub, topic)
    read = Map.merge(read, %{name: named, ask: ask, clock: read.now})
    name = :"host_telemetry_#{inspect(test)}"

    start_supervised!({HostTelemetry, name: name, poll: false, read: read, topic: topic})
    {name, &Agent.update(set, fn values -> Map.merge(values, &1) end)}
  end

  defp tick(server) do
    reading = HostTelemetry.tick(server)
    {reading, reads()}
  end

  defp reads(seen \\ []) do
    receive do
      {:read, key} -> reads([key | seen])
    after
      0 -> Enum.sort(seen)
    end
  end

  defp proc(ppid, pgid, ticks, rss \\ 0),
    do: %{ppid: ppid, pgid: pgid, ticks: ticks, cpu: nil, rss: rss}

  describe "when it reads" do
    test "with nobody there it reads once in each slot, and asks no agent what it does" do
      {server, set} = machine(%{memory: %{memory_total: 8, memory_free: 4}})
      assert {%{memory_total: 8, working: nil}, reads} = tick(server)
      assert :trees in reads
      set.(%{now: 14_000})
      assert {_reading, []} = tick(server)
      set.(%{now: 15_000})
      assert {%{working: nil}, [_ | _]} = tick(server)
    end

    test "a viewer brings the agents, until it says so no more, ends or falls silent" do
      {server, set} = machine(%{})
      viewer = {self(), "meters"}
      :ok = HostTelemetry.watch(:here, viewer, server)
      assert {%{working: []}, _reads} = tick(server)

      :ok = HostTelemetry.unwatch(viewer, server)
      set.(%{now: 15_000})
      assert {%{working: nil}, _reads} = tick(server)

      page = spawn(fn -> receive(do: (:stop -> :ok)) end)
      :ok = HostTelemetry.watch(:here, {page, "meters"}, server)
      assert {%{working: []}, _reads} = tick(server)
      ref = Process.monitor(page)
      Process.exit(page, :kill)
      assert_receive {:DOWN, ^ref, :process, ^page, :killed}
      # The server hears of the end on its own monitor, which may come a moment later.
      Ontic.RuntimeCase.eventually(fn -> :sys.get_state(server).viewers == %{} end, 1_000)
      set.(%{now: 30_000})
      assert {%{working: nil}, _reads} = tick(server)

      :ok = HostTelemetry.watch(:here, viewer, server)
      # It has heard of the viewer before the clock moves.
      assert {%{working: []}, _reads} = tick(server)
      set.(%{now: 100_000})
      assert {%{working: []}, _reads} = tick(server)
      set.(%{now: 105_000})
      assert {%{working: nil}, _reads} = tick(server)
    end

    test "a linked machine that asks counts as a viewer for a few seconds" do
      {server, set} = machine(%{})
      HostTelemetry.look("annex", server)
      assert {%{working: []}, _reads} = tick(server)
      set.(%{now: 15_000})
      assert {%{working: nil}, _reads} = tick(server)
    end

    test "a page that shows a linked machine asks that one, and names nobody of this one" do
      answer = %{HostTelemetry.unknown() | cpu: 0.5, working: []}
      {server, set} = machine(%{ask: {answer, nil}})
      :ok = HostTelemetry.watch("annex", {self(), "annex"}, server)
      assert {%{working: nil}, _reads} = tick(server)
      assert_receive {:asked, "annex", 0}
      assert_receive {:host_telemetry_changed, "annex", ^answer}
      assert HostTelemetry.linked_history("annex", server) == History.new()

      # It sends its history, and is asked for what comes after that.
      column = &History.column(&1, reading(%{cpu: 0.5}), 0.4, %{})
      set.(%{ask: {answer, %{History.new() | columns: [column.(8), column.(7)]}}})
      tick(server)
      assert_receive {:host_telemetry_changed, "annex", ^answer}
      set.(%{ask: {answer, %{History.new() | columns: [column.(9), column.(8)]}}})
      tick(server)
      assert_receive {:asked, "annex", 8}
      assert_receive {:host_telemetry_changed, "annex", ^answer}
      slots = fn -> Enum.map(HostTelemetry.linked_history("annex", server).columns, & &1.slot) end
      assert slots.() == [9, 8, 7]

      :ok = HostTelemetry.unwatch({self(), "annex"}, server)
      tick(server)
      assert slots.() == []
    end
  end

  test "the CPU is the busy share since the last reading, and unknown after a sleep" do
    {server, set} = machine(%{cpu: {100, 1_000}})
    assert {%{cpu: nil, cores: 2}, _reads} = tick(server)
    set.(%{now: 15_000, cpu: {350, 2_000}})
    assert {%{cpu: 0.25}, _reads} = tick(server)
    set.(%{now: 90_000, cpu: {900, 3_000}})
    assert {%{cpu: nil}, _reads} = tick(server)
  end

  test "it tells the pages only what they would draw otherwise" do
    memory = %{memory_total: 64 * @gib, memory_free: 32 * @gib}
    {server, set} = machine(%{memory: memory})
    tick(server)
    assert_received {:host_telemetry_changed, :here, %{memory_total: _}}

    set.(%{now: 15_000, memory: %{memory | memory_free: 32 * @gib + 1_000_000}})
    tick(server)
    refute_received {:host_telemetry_changed, _machine, _reading}

    set.(%{now: 30_000, memory: %{memory | memory_free: 31 * @gib}})
    tick(server)
    assert_received {:host_telemetry_changed, :here, _reading}
  end

  test "a reading that breaks is unknown alone" do
    {server, _set} = machine(%{memory: nil, cpu: nil, disk: nil, kinds: nil})
    assert {reading, _reads} = tick(server)
    assert reading == HostTelemetry.unknown()
  end

  describe "the history" do
    @describetag spec: "ontic.platform.host_history"

    defp reading(values), do: Map.merge(HostTelemetry.unknown(), values)

    defp agent(id, cpu, rss),
      do: %{session_id: id, name: "Agent #{id}", domain: :work, doing: "x", cpu: cpu, rss: rss}

    test "is kept while nobody looks, with what each agent took and its name once" do
      tree = fn ticks -> %{"a" => %{10 => proc(1, 10, ticks, 7)}} end
      memory = %{memory_total: 100, memory_free: 10}
      {server, set} = machine(%{memory: memory, cpu: {0, 1_000}, trees: tree.(0)})
      tick(server)
      set.(%{now: 15_000, cpu: {500, 2_000}, trees: tree.(1_500)})
      tick(server)

      assert %{columns: [now, first], names: %{"a" => %{name: "Agent a"} = name}} =
               HostTelemetry.history(server)

      refute is_map_key(name, :doing)
      # 15 seconds of one core out of two.
      assert %{slot: 1, load: 0.2, agents: %{"a" => %{cpu: 0.5, rss: 7}}} = now
      assert %{cpu: 0.5, memory_total: 100, memory_free: 10, working: nil} = now.reading
      assert %{slot: 0, reading: %{cpu: nil}, agents: %{"a" => %{cpu: nil}}} = first
      assert first.tones == %{cpu: :quiet, memory: :ink, disk: :quiet}
    end

    test "knows the total alone when the processes cannot be read" do
      {server, _set} = machine(%{memory: %{memory_total: 100, memory_free: 10}, trees: nil})
      tick(server)

      assert %{columns: [%{reading: %{memory_free: 10}, agents: nil}]} =
               HostTelemetry.history(server)
    end

    test "weighs the readings of a slot by the time each covers, and keeps who ended in it" do
      add = &History.add(&1, 4, reading(%{cpu: &2}), &3, &4, %{})

      assert %{columns: [column]} =
               History.new()
               |> add.(0.9, [agent("a", 0.8, 5), agent("b", 0.1, 5)], 1_000)
               |> add.(0.5, [agent("b", 0.5, 6)], 3_000)

      assert_in_delta column.reading.cpu, 0.6, 0.001
      assert_in_delta column.agents["a"].cpu, 0.2, 0.001
      assert %{rss: 0} = column.agents["a"]
      assert_in_delta column.agents["b"].cpu, 0.4, 0.001
      assert %{rss: 6} = column.agents["b"]
    end

    test "holds 10 minutes, leaves out what nobody read and forgets the names with their columns" do
      add = &History.add(&1, &2, reading(%{cpu: 0.5}), &3, 15_000, %{})
      history = History.new() |> add.(1, [agent("a", 0.1, 1)]) |> add.(3, [agent("b", 0.1, 1)])
      assert Enum.map(history.columns, & &1.slot) == [3, 1]
      assert Map.keys(history.names) == ["a", "b"]

      history = add.(history, 41, [])
      assert Enum.map(history.columns, & &1.slot) == [41, 3]
      assert Map.keys(history.names) == ["b"]

      # A clock that was set back.
      assert %{columns: [%{slot: 7}], names: names} = add.(history, 7, [])
      assert names == %{}
    end

    test "of a linked machine starts anew when its clock went back or its domains changed" do
      part = fn slots, domains ->
        columns =
          for slot <- slots,
              do: History.column(slot, reading(%{}), nil, %{"a" => %{cpu: nil, rss: 1}})

        %{History.new() | columns: columns, names: %{"a" => %{name: "A"}}, domains: domains}
      end

      slots = &Enum.map(&1.columns, fn column -> column.slot end)
      both = [:work, :personal]
      history = History.merge(History.new(), part.([50, 49], both))
      assert slots.(History.merge(history, part.([51, 50], both))) == [51, 50, 49]
      assert slots.(History.merge(history, part.([90, 89], both))) == [90, 89]
      assert slots.(History.merge(history, part.([12, 11], both))) == [12, 11]
      assert slots.(History.merge(history, part.([51], [:work]))) == [51]
    end

    test "says where work waited" do
      full = %{cpu: 0.95, memory_total: 100, memory_free: 50, memory_stall: 12.0}

      history =
        History.add(History.new(), 1, reading(full), nil, 15_000, %{ratio: 1.4, band: :hot})

      assert %{columns: [%{load: 1.4, tones: %{cpu: :stuck, memory: :stuck}}]} = history
    end
  end

  describe "tone/3" do
    defp tone(values, part, band \\ :unknown),
      do: HostTelemetry.tone(Map.merge(HostTelemetry.unknown(), values), part, band)

    test "a busy CPU is red only when more wants to run than it has cores" do
      assert tone(%{cpu: 0.5}, :cpu, :hot) == :quiet
      assert tone(%{cpu: 0.95}, :cpu, :warm) == :ink
      assert tone(%{cpu: 0.95}, :cpu, :hot) == :stuck
      assert tone(%{}, :cpu, :hot) == :quiet
    end

    test "memory goes by the pressure the system names, and by its fill without one" do
      full = %{memory_total: 100, memory_free: 4}
      assert tone(full, :memory) == :stuck
      assert tone(Map.put(full, :memory_stall, 0.0), :memory) == :ink
      assert tone(Map.put(full, :memory_level, :normal), :memory) == :ink
      half = %{memory_total: 100, memory_free: 50}
      assert tone(half, :memory) == :quiet
      assert tone(Map.put(half, :memory_level, :warning), :memory) == :ink
      assert tone(Map.put(half, :memory_level, :critical), :memory) == :stuck
      assert tone(Map.put(half, :memory_stall, 12.0), :memory) == :stuck
    end

    test "swap is never red, and a disk is from where the low disk notice comes" do
      assert tone(%{swap_total: 4, swap_used: 4}, :swap) == :ink
      assert tone(%{swap_total: 4, swap_used: 1}, :swap) == :quiet
      disk = &%{disk_total: 500_000_000_000, disk_free: &1}
      assert tone(disk.(200_000_000_000), :disk) == :quiet
      assert tone(disk.(20_000_000_000), :disk) == :ink
      assert tone(disk.(4_000_000_000), :disk) == :stuck
    end
  end

  test "the figures cross to another machine with nobody's name, and nonsense is unknown alone" do
    reading = %{
      HostTelemetry.unknown()
      | cpu: 0.25,
        cores: 8,
        memory_total: 100,
        memory_free: 40,
        memory_level: :warning,
        swap_total: 0,
        swap_used: 0,
        working: [%{name: "Garden plan"}],
        more: 3
    }

    json = reading |> HostTelemetry.to_json() |> Jason.encode!()
    refute json =~ "Garden"
    assert HostTelemetry.from_json(Jason.decode!(json)) == %{reading | working: nil, more: 0}

    assert HostTelemetry.to_json(HostTelemetry.unknown()) == nil
    assert HostTelemetry.from_json(nil) == HostTelemetry.unknown()

    odd = %{"cpu" => 7, "cores" => "8", "memory_total" => 10, "memory_free" => 11}
    odd = Map.merge(odd, %{"memory_level" => "odd", "disk_total" => -1, "swap_used" => 5})
    assert HostTelemetry.from_json(odd) == %{HostTelemetry.unknown() | memory_total: 10}
  end

  describe "what the systems print" do
    test "/proc/meminfo" do
      text = """
      MemTotal:       64000000 kB
      MemFree:         8000000 kB
      MemAvailable:   40000000 kB
      Buffers:         1000000 kB
      Cached:         25000000 kB
      SwapCached:            0 kB
      SReclaimable:    2000000 kB
      SwapTotal:       4000000 kB
      SwapFree:        3000000 kB
      HugePages_Total:       0
      """

      kb = 1024

      assert Readings.linux_memory(text) == %{
               memory_total: 64_000_000 * kb,
               memory_free: 40_000_000 * kb,
               memory_cached: 28_000_000 * kb,
               memory_app: 28_000_000 * kb,
               swap_total: 4_000_000 * kb,
               swap_used: 1_000_000 * kb
             }

      assert %{memory_total: nil, memory_app: nil, swap_used: nil} = Readings.linux_memory("")
    end

    test "/proc/pressure and a container's own CPU limit" do
      text = "some avg10=12.50 avg60=3.10 avg300=0.40 total=1\nfull avg10=0.00 avg60=0.00\n"
      assert Readings.stall(text) == 12.5
      assert Readings.stall("odd") == nil

      stat = "usage_usec 1500000\nuser_usec 1000000\n"
      assert Readings.limited("200000 100000\n", stat, 4_000_000) == {1_500_000, 8_000_000}
      assert Readings.limited("max 100000\n", stat, 4_000_000) == nil
    end

    test "vm_stat and sysctl on macOS" do
      vm_stat = """
      Mach Virtual Memory Statistics: (page size of 16384 bytes)
      Pages free:                               10000.
      Pages active:                            500000.
      Pages wired down:                        200000.
      Pages purgeable:                          50000.
      "Translation faults":                1234567890.
      Anonymous pages:                         450000.
      Pages stored in compressor:              700000.
      Pages occupied by compressor:            150000.
      """

      sysctl = """
      hw.memsize: 34359738368
      kern.memorystatus_vm_pressure_level: 2
      vm.swapusage: total = 4096.00M  used = 1434,25M  free = 2661.75M  (encrypted)
      """

      page = 16_384

      assert Readings.mac_memory(sysctl, vm_stat) == %{
               memory_total: 34_359_738_368,
               memory_free: 34_359_738_368 - 750_000 * page,
               memory_app: 400_000 * page,
               memory_wired: 200_000 * page,
               memory_compressed: 150_000 * page,
               memory_level: :warning,
               swap_total: 4 * @gib,
               swap_used: 1_503_920_128
             }

      assert %{memory_free: nil, memory_app: nil, swap_total: nil} = Readings.mac_memory("", "")
    end

    test "/proc/<pid>/stat, with any name, and ps" do
      rest = "S 10 20 20 0 -1 4194560 1 2 3 4 700 50 1 2 20 0 8 0 900 1000000 300 184467"
      proc = %{ppid: 10, pgid: 20, ticks: 750, cpu: nil, rss: 300 * 4096}
      assert Readings.proc("42 (node) #{rest}", 4096) == proc
      assert Readings.proc("42 (a) S 1 (b\n) #{rest}", 4096) == proc
      assert Readings.proc("42 (node) S 1", 4096) == nil

      assert Readings.ps("  1   0   1   0,5  2048\n 42  1 42 150.0 1024\nodd\n") == %{
               1 => %{ppid: 0, pgid: 1, ticks: nil, cpu: 0.5, rss: 2048 * 1024},
               42 => %{ppid: 1, pgid: 42, ticks: nil, cpu: 150.0, rss: 1024 * 1024}
             }
    end
  end

  describe "a session's processes" do
    test "are its harness's, all below it and its group's, and nobody else's" do
      procs = %{
        1 => proc(0, 1, 0),
        10 => proc(1, 10, 0),
        11 => proc(10, 10, 0),
        12 => proc(11, 12, 0),
        # Its parent ended, and the group stayed.
        13 => proc(1, 10, 0),
        20 => proc(1, 20, 0),
        21 => proc(20, 20, 0)
      }

      trees = Working.trees([{"a", 10}, {"b", 20}, {"gone", 99}], procs)

      assert Map.new(trees, fn {id, tree} -> {id, tree |> Map.keys() |> Enum.sort()} end) ==
               %{"a" => [10, 11, 12, 13], "b" => [20, 21]}
    end

    test "take a share of all cores since the last look, the busiest first" do
      before = %{"a" => %{10 => proc(1, 10, 100)}, "b" => %{20 => proc(1, 20, 0)}}

      now = %{
        "a" => %{10 => proc(1, 10, 150, 5), 11 => proc(10, 10, 50, 7)},
        "b" => %{20 => proc(1, 20, 400, 1)}
      }

      # One second on two cores in five, then four.
      assert Working.used(now, before, 5_000, 2) == [{"b", 0.4, 1}, {"a", 0.1, 12}]
      assert [{"a", nil, 12}, {"b", nil, 1}] = Working.used(now, nil, nil, 2)

      mac = %{"a" => %{10 => %{proc(1, 10, nil, 5) | cpu: 150.0}}}
      assert Working.used(mac, nil, nil, 10) == [{"a", 0.15, 5}]
    end
  end

  test "a running call reads as its command or its words" do
    assert Working.step(
             %{name: "Bash", input: %{"command" => "mix test test/a_test.exs"}},
             :running
           ) ==
             {"mix test a_test.exs", true}

    assert {"Reading " <> _file, false} =
             Working.step(%{name: "Read", input: %{"file_path" => "/a/b.ex"}}, :running)

    assert Working.step(nil, :running) == {"Thinking", false}
    assert Working.step(nil, :idle) == {nil, false}
  end

  test "this machine reads" do
    read = Readings.all()
    assert {busy, all} = read.cpu.()
    assert busy <= all
    assert %{memory_total: total, memory_free: free} = read.memory.()
    assert free in 0..total

    # A shell that waits for the program it started.
    port = Port.open({:spawn_executable, "/bin/sh"}, args: ["-c", "cat; true"])
    {:os_pid, pid} = Port.info(port, :os_pid)
    id = Ecto.UUID.generate()
    {:ok, _} = Registry.register(Ontic.Runtime.Registry, {:harness_process, id}, pid)

    Ontic.RuntimeCase.eventually(fn -> map_size(read.trees.()[id] || %{}) >= 2 end, 2_000)
    assert %{^pid => %{rss: rss}} = tree = read.trees.()[id]
    assert rss > 100_000
    assert [{^id, _cpu, all}] = Working.used(%{id => tree}, nil, nil, 1)
    assert all > rss
    Port.close(port)
  end
end
