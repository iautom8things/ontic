defmodule OnticWeb.MachineViewTest do
  # What the Machine section says of ten minutes of a made-up machine.
  use ExUnit.Case, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.machine_section"

  alias Ontic.Ops.{HostLoad, HostTelemetry}
  alias Ontic.Ops.HostTelemetry.History
  alias Ontic.Stamp
  alias OnticWeb.MachineView

  @gib 2 ** 30
  # A slot at a full minute.
  @start 7_000_000

  # One column for each of `slots`, from its values. `agents` are `{id, cpu, gigabytes}`.
  defp history(slots) do
    for {values, i} <- Enum.with_index(slots), values, reduce: History.new() do
      history ->
        {agents, values} = Map.pop(values, :agents, [])
        {load, values} = Map.pop(values, :load, 0.5)
        base = %{cpu: 0.2, cores: 16, memory_total: 64 * @gib, memory_free: 40 * @gib}
        reading = HostTelemetry.unknown() |> Map.merge(base) |> Map.merge(values)
        load = %{ratio: load, band: HostLoad.band(load)}
        working = agents && Enum.map(agents, &agent/1)
        History.add(history, @start + i, reading, working, 15_000, load)
    end
  end

  defp agent({id, cpu, gigabytes}), do: agent({id, cpu, gigabytes, :work})

  defp agent({id, cpu, gigabytes, domain}) do
    %{session_id: id, slug: id, name: String.upcase(id), harness: :claude, model: nil}
    |> Map.merge(%{domain: domain, cpu: cpu, rss: round(gigabytes * @gib)})
  end

  defp says(said), do: Enum.map_join(said.says, &if(&1 == :lead, do: "LEAD", else: &1))
  defp clock(i), do: Stamp.clock(History.at(@start + i))
  defp times(values, n), do: List.duplicate(values, n)

  describe "the word for the machine" do
    test "is busy since the first raised column, and names who takes the most" do
      busy = %{cpu: 0.8, load: 2.5, agents: [{"a", 0.5, 1}, {"b", 0.1, 2}]}
      view = MachineView.new(history(times(%{}, 4) ++ times(busy, 9)))
      assert %{tone: :ink, part: :cpu, by: :cpu, since: since} = view
      assert since == @start + 4
      assert %{word: "Busy", for: "for 2 min"} = said = MachineView.verdict(view)
      assert says(said) == "The load is 2.50×. LEAD takes the most, 50%."
      assert view.lead.name == "A"
      assert %{since: %{says: "busy since " <> at}} = MachineView.json(view, nil, MapSet.new())
      assert at == clock(4)
    end

    test "changes only after a full column, in both directions" do
      tone = &MachineView.new(history(&1)).tone
      {calm, busy, waits} = {%{}, %{memory_free: 8 * @gib}, %{memory_stall: 20.0}}
      assert tone.([calm, calm, busy]) == :quiet
      assert tone.([calm, busy, busy]) == :ink
      assert tone.([busy, busy, calm]) == :ink
      assert tone.([busy, calm, calm]) == :quiet
      assert tone.([calm, busy, calm, busy, calm]) == :quiet
      # Two raised columns are busy, though only one of them waited.
      assert tone.([calm, busy, waits]) == :ink
      # What came before a gap says nothing about now.
      assert tone.([busy, busy, nil, calm]) == :quiet
    end

    test "goes by the load alone, as the sidebar does, and says why" do
      said = fn load, cpu ->
        view = MachineView.new(history([%{}, %{load: load, cpu: cpu}]))
        {view.tone, MachineView.brief(view).word, says(MachineView.verdict(view))}
      end

      assert said.(0.5, 0.3) == {:quiet, "Calm", "Nothing is near its limit."}
      fine = &"The load is #{&1}. Below 2× nothing waits long."
      assert said.(1.5, 0.99) == {:quiet, "Calm", fine.("1.50×")}
      assert said.(1.996, 0.75) == {:quiet, "Calm", fine.("1.99×")}
      assert said.(0.9, 0.95) == {:quiet, "Calm", fine.("0.90×")}
      # The machine held this state itself, so it stands from its first column on.
      assert said.(2.5, 0.4) == {:ink, "Busy", "The load is 2.50×. "}
      assert said.(3.4, 0.4) == {:stuck, "Waits for the CPU", "The load is 3.40×. "}

      full = %{memory_free: (6.4 * @gib) |> round()}
      full = MachineView.new(history([%{}, full, full]))
      assert %{word: "Busy", says: ["Memory is 90% full. "]} = MachineView.verdict(full)
    end

    test "says for how long only when its begin is known" do
      assert %{since: nil} = view = MachineView.new(history(times(%{load: 2.5}, 5)))
      assert MachineView.verdict(view).for == nil
      assert %{since: nil} = MachineView.new(history([%{}, nil] ++ times(%{load: 2.5}, 3)))
    end

    test "in trouble names what is short, and whose memory grew since when" do
      waits =
        &%{memory_free: 2 * @gib, memory_stall: 20.0, agents: [{"a", 0.1, &1}, {"b", 0.6, 1}]}

      history =
        history([%{agents: [{"a", 0.1, 3}]}, %{agents: [{"a", 0.1, 4}]}, waits.(9), waits.(14.2)])

      view = MachineView.new(history)
      assert %{tone: :stuck, part: :memory, by: :memory, lead: %{name: "A"}} = view
      said = MachineView.verdict(view)
      assert %{mark: :waits, word: "Work waits for memory", for: "for 1 min"} = said
      assert says(said) == "LEAD holds 14.2 GB, 11 GB more than at #{clock(0)}."
      assert MachineView.brief(view) == %{mark: :waits, word: "Waits for memory", for: nil}
    end

    test "knows a machine at rest, one that cannot be read in full and one out of reach" do
      assert %{word: "Calm"} = MachineView.verdict(MachineView.new(history([%{}, %{}])))

      for {columns, word} <- [{1, "No CPU figure yet"}, {2, "CPU unknown"}] do
        view = MachineView.new(history(times(%{cpu: nil}, columns)))

        assert %{word: ^word, says: ["Memory and disk are calm."]} = MachineView.verdict(view)

        assert [%{says: "No CPU figure then."} | _] =
                 MachineView.json(view, nil, MapSet.new()).columns
      end

      view = MachineView.new(history(times(%{memory_free: nil}, 2)))

      assert %{word: "Memory unknown", says: ["CPU and disk are calm."]} =
               MachineView.verdict(view)

      assert MachineView.figures(hd(view.columns)).memory == %{share: nil, words: "not read"}

      away = [away?: true, slot: @start + 14, heard: History.at(@start + 2)]
      view = MachineView.new(history(times(%{cpu: 0.95}, 3)), away)
      assert %{word: "Offline", for: "for 3 min", says: [says]} = MachineView.verdict(view)
      assert says == "Last heard #{Stamp.at(History.at(@start + 2))}. The figures are from then."
      assert %{off: true, now: now, heard: heard} = MachineView.json(view, nil, MapSet.new())
      assert now - heard == 12
    end

    test "names the day when a machine is away for days" do
      now = DateTime.utc_now()

      for {hours, lasted} <- [{1, "for 60 min"}, {5, "for 5 hours"}, {24 * 9, "for 9 days"}] do
        heard = DateTime.add(now, -hours, :hour)
        slot = History.slot(DateTime.to_unix(now))
        view = MachineView.new(history([%{}]), away?: true, slot: slot, heard: heard)
        assert %{for: ^lasted, says: [says]} = MachineView.verdict(view)
        assert says == "Last heard #{Stamp.at(heard)}. The figures are from then."
        assert MachineView.brief(view) == %{mark: :gone, word: "Offline", for: nil}
        assert %{since: %{says: axis}} = MachineView.json(view, nil, MapSet.new())
        assert axis == "last heard #{Stamp.stamp(heard)}"
      end

      assert Stamp.at(DateTime.add(now, -9, :day)) =~ ~r/^on \w+ \d+/
    end
  end

  test "two rows change places only when one was clearly ahead for a minute" do
    order = fn slots, before -> MachineView.new(history(slots), before: before).order end
    first = %{agents: [{"a", 0.3, 1}, {"b", 0.2, 1}]}
    ahead = %{agents: [{"a", 0.2, 1}, {"b", 0.3, 1}]}
    close = %{agents: [{"a", 0.2, 1}, {"b", 0.21, 1}]}
    before = MachineView.new(history(times(first, 4)))
    assert before.order == ["a", "b"]
    assert order.(times(first, 4) ++ times(ahead, 3), before) == ["a", "b"]
    assert order.(times(first, 4) ++ times(ahead, 4), before) == ["b", "a"]
    assert order.(times(first, 4) ++ times(close, 9), before) == ["a", "b"]
  end

  test "who may not be named is in others, with no name, no id and no count" do
    both = %{cpu: 0.8, load: 2.5, agents: [{"seen", 0.1, 1}, {"hidden", 0.4, 3, :personal}]}
    opts = [shows?: &(&1 == :work), whole?: false]
    view = MachineView.new(history([%{}] ++ times(both, 3)), opts)

    assert [%{name: "SEEN"}] = view.rows
    assert_in_delta view.others.took, 0.4, 0.001
    assert_in_delta view.rest, 0.3, 0.001
    # Another one takes more, so nobody is said to take the most.
    assert says(MachineView.verdict(view)) == "The load is 2.50×. "

    # Where work waits the sentence says so without them.
    short = Map.merge(both, %{memory_free: 2 * @gib, memory_stall: 20.0})
    short = MachineView.new(history([%{}] ++ times(short, 3)), opts)
    assert says(MachineView.verdict(short)) == "62 of 64 GB are in use."

    json = MachineView.json(view, nil, MapSet.new())
    assert json.names == %{"seen" => "SEEN"}
    refute json.whole

    assert %{agents: %{"seen" => [0.1, 1024]}, hidden: [0.4, 3072], tops: [nil, nil]} =
             hd(json.columns)

    refute inspect(json) =~ ~r/hidden"|HIDDEN/

    # A page that sees one of them alone cannot tell that there is another.
    alone = %{cpu: 0.8, agents: [{"seen", 0.1, 1}]}
    alone = MachineView.new(history([%{}] ++ times(alone, 3)), opts)
    assert MachineView.json(alone, nil, MapSet.new()).whole == json.whole
  end

  test "over a link for one domain the rest may hide somebody, so one leads only above it" do
    view = fn cpu, memory ->
      column = %{cpu: 0.8, load: 2.5, agents: [{"a", cpu, memory}, {"b", 0.1, 1}]}
      one = %{history([%{}] ++ times(column, 3)) | domains: [:work]}
      MachineView.new(one, whole?: false)
    end

    # The rest takes 30%, then 50%.
    assert says(MachineView.verdict(view.(0.4, 1))) ==
             "The load is 2.50×. LEAD takes the most, 40%."

    below = view.(0.2, 1)
    assert says(MachineView.verdict(below)) == "The load is 2.50×. "
    assert_in_delta below.rest, 0.5, 0.001
    assert_in_delta below.others.took, 0.1, 0.001

    # So it is for each column in the past, by its part: 24 GB are in use.
    assert %{hidden: [_, 0], tops: [nil, nil]} =
             hd(MachineView.json(below, nil, MapSet.new()).columns)

    assert %{tops: ["a", nil]} = hd(MachineView.json(view.(0.4, 1), nil, MapSet.new()).columns)
    assert %{tops: [nil, "a"]} = hd(MachineView.json(view.(0.2, 13), nil, MapSet.new()).columns)
  end

  test "the page gets all columns once, then those that are new, with new names alone" do
    slots = [%{agents: [{"a", 0.1, 1}]}, %{agents: [{"a", 0.1, 1}, {"b", 0.1, 1}]}]
    view = MachineView.new(history(slots))
    assert %{all: true, columns: [_, _], names: names} = MachineView.json(view, nil, MapSet.new())
    assert Map.keys(names) == ["a", "b"]

    assert %{all: false, columns: [column], names: %{"b" => "B"} = names} =
             MachineView.json(view, @start + 1, MapSet.new(["a"]))

    assert map_size(names) == 1
    assert column.s == @start + 1
    assert column.at == clock(1)
  end

  test "a column whose processes were not read has the total alone" do
    view = MachineView.new(history([%{agents: nil}, %{agents: [{"a", 0.1, 1}]}]))
    assert view.total?

    assert [_, %{agents: nil, hidden: nil, tops: nil}] =
             MachineView.json(view, nil, MapSet.new()).columns

    assert %{rows: nil, lead: nil, order: []} = MachineView.new(history([%{agents: nil}]))
  end

  test "the figures in words" do
    used = %{memory_free: 40.6 * @gib, memory_app: 17.3 * @gib, memory_cached: 38.9 * @gib}
    used = Map.new(used, fn {key, n} -> {key, round(n)} end)
    disk = %{disk_total: 160_000_000_000, disk_free: 22_000_000_000}
    view = MachineView.new(history([Map.merge(%{load: 0.879}, Map.merge(used, disk))]))
    figures = MachineView.figures(hd(view.columns))
    assert figures.cpu.words == "0.87× load · 16 cores"
    assert figures.memory.words == "23.4 of 64 GB · 17.3 apps · 38.9 cached"
    assert %{words: "138 of 160 GB", free: "22 GB free"} = figures.disk

    swap = %{swap_total: 8 * @gib, swap_used: 7 * @gib}
    view = MachineView.new(history([swap]))
    assert MachineView.figures(hd(view.columns)).memory.words == "24 of 64 GB · swap 7 of 8 GB"
  end
end
