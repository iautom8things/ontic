defmodule Ontic.Fleet.SchedulerTest do
  # Which machine a start goes to, on made-up machines: a pure function.
  use ExUnit.Case, async: true

  @moduletag :workers
  @moduletag spec: "ontic.workers.scheduler"

  alias Ontic.Fleet.Scheduler
  alias Ontic.Ops.Capacity

  # A machine with `cores`, the share of them that is free and the speed of one.
  defp machine(name, cores, free, fields \\ []) do
    {capacity, fields} = Keyword.pop(fields, :capacity, %{})

    known = %{cores: cores, cpu_free: free, free_cores: cores * free, speed: 100.0}
    capacity = Capacity.unknown() |> Map.merge(known) |> Map.merge(capacity)
    Map.merge(%{name: name, capacity: capacity, places: 4, cpu_before: free}, Map.new(fields))
  end

  defp names(here, linked, start \\ []) do
    start = Map.merge(%{work: :heavy, how: :auto}, Map.new(start))
    for {name, _why} <- Scheduler.choose(here, linked, start), do: name
  end

  defp unknown(name), do: %{name: name, capacity: Capacity.unknown(), places: nil}

  test "work stays while this machine has room, however idle the others are" do
    here = machine("studio", 10, 0.4)
    assert names(here, [machine("workshop", 64, 1.0)]) == ["studio"]
    assert names(here, []) == ["studio"]
    assert names(here, [machine("workshop", 64, 1.0)], work: :light) == ["studio"]
  end

  test "one busy reading moves nothing, two in a row or no free place do" do
    big = machine("workshop", 32, 0.9)
    assert names(machine("studio", 10, 0.05, cpu_before: 0.6), [big]) == ["studio"]
    assert names(machine("studio", 10, 0.05, cpu_before: nil), [big]) == ["studio"]
    assert names(machine("studio", 10, 0.05), [big]) == ["workshop", "studio"]
    assert names(machine("studio", 10, 0.9, places: 0), [big]) == ["workshop", "studio"]
  end

  test "heavy work goes only to clearly more, never to a small idle machine" do
    # Busy, and still with more to give than half of a small one's all.
    here = machine("studio", 16, 0.14)
    small = machine("mini", 4, 0.9)
    assert names(here, [small]) == ["studio"]
    assert names(here, [small, machine("workshop", 16, 0.5)]) == ["workshop", "studio"]
    # A question needs a place and nothing more.
    assert names(here, [small], work: :light) == ["mini", "studio"]
  end

  test "a machine short of memory or disk, full or away gets nothing by itself" do
    here = machine("studio", 10, 0.05)

    others = [
      machine("a", 32, 0.9, capacity: %{memory_level: :critical}),
      machine("b", 32, 0.9, capacity: %{disk_free: 0}),
      machine("c", 32, 0.9, places: 0),
      machine("d", 32, 0.9, takes?: false)
    ]

    assert names(here, others) == ["studio"]
    assert names(here, others, how: :spread) == ["studio"]
  end

  test "what is unknown neither fills this machine nor sends work away" do
    big = machine("workshop", 32, 0.9)
    assert names(unknown("studio"), [big]) == ["studio"]
    assert names(machine("studio", 10, 0.05), [unknown("workshop")]) == ["studio"]
    # Heavy work cannot be compared then, and a light start has room there.
    full = %{unknown("studio") | places: 0}
    assert names(full, [unknown("workshop")]) == ["studio"]
    assert names(full, [unknown("workshop")], work: :light) == ["workshop", "studio"]
  end

  test "a start that may not move stays, also when it is spread" do
    here = machine("studio", 10, 0.0, places: 0)
    big = machine("workshop", 32, 0.9)
    why = "Its branch is only here."

    for how <- [:auto, :spread] do
      start = %{work: :heavy, how: how, stays: why}
      assert Scheduler.choose(here, [big], start) == [{"studio", why}]
    end
  end

  test "why a start may not leave" do
    assert Scheduler.stays(%{}) == nil
    assert Scheduler.stays(%{named?: false, branch_here?: false}) == nil

    for key <- ~w(named? sent_here? approved? branch_here? base_unknown? crosses?)a do
      assert Scheduler.stays(%{key => true}) =~ ~r/^(This|It|Its) .+\.$/
    end
  end

  test "six starts at once spread over the machines instead of all picking one" do
    machines = [
      machine("studio", 8, 1.0),
      machine("workshop", 8, 1.0),
      machine("annex", 8, 1.0, places: 1)
    ]

    picked =
      Enum.reduce(1..6, %{}, fn _n, picks ->
        [here | linked] = for m <- machines, do: Map.put(m, :picks, picks[m.name] || 0)
        [first | _] = names(here, linked, how: :spread)
        Map.update(picks, first, 1, &(&1 + 1))
      end)

    assert picked == %{"studio" => 3, "workshop" => 2, "annex" => 1}
  end

  test "it says where and why" do
    here = machine("studio", 10, 0.9, places: 0)

    assert [{"workshop", "Started on workshop, studio has no free place."}, {"studio", _}] =
             Scheduler.choose(here, [machine("workshop", 32, 0.9)], %{work: :heavy, how: :auto})

    assert Scheduler.full(machine("studio", 10, 0.05)) == "studio is busy"
    assert Scheduler.full(machine("studio", 10, 0.9)) == nil
  end
end
