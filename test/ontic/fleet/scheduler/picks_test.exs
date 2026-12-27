defmodule Ontic.Fleet.Scheduler.PicksTest do
  # The count of the last choices, on made-up machines and a clock the test sets.
  use ExUnit.Case, async: true

  @moduletag :workers
  @moduletag spec: "ontic.workers.scheduler"

  alias Ontic.Fleet.Scheduler.Picks
  alias Ontic.Ops.Capacity

  @heavy %{work: :heavy, how: :spread}
  @light %{work: :light, how: :auto}

  setup do
    clock = start_supervised!({Agent, fn -> 1_000 end})
    name = :"picks_#{System.unique_integer([:positive])}"
    now = fn -> Agent.get(clock, & &1) end
    start_supervised!({Picks, name: name, now: now})
    {:ok, picks: name, set: fn at -> Agent.update(clock, fn _ -> at end) end}
  end

  defp machine(name, fields \\ []) do
    known = %{cores: 8, cpu_free: 1.0, free_cores: 8.0, speed: 100.0}

    %{name: name, capacity: Map.merge(Capacity.unknown(), known), places: 8, read_at: 0}
    |> Map.merge(Map.new(fields))
  end

  defp first(picks, id, here, linked, start) do
    [{name, _why} | _] = Picks.choose(picks, id, here, linked, start)
    name
  end

  test "six starts at the same moment spread", %{picks: picks} do
    chosen =
      1..6
      |> Task.async_stream(fn n ->
        first(picks, "start-#{n}", machine("studio"), [machine("annex")], @heavy)
      end)
      |> Enum.frequencies_by(fn {:ok, name} -> name end)

    assert chosen == %{"studio" => 3, "annex" => 3}
  end

  test "a pick ends by itself after two minutes", %{picks: picks, set: set} do
    here = machine("studio", places: 0)
    annex = machine("annex", places: 1)
    assert first(picks, "a", here, [annex], @light) == "annex"

    set.(1_000 + 119_999)
    assert first(picks, "b", here, [annex], @light) == "studio"
    set.(1_000 + 120_000)
    assert first(picks, "c", here, [annex], @light) == "annex"
  end

  test "the same start again counts once, and a start that runs nowhere not at all", ctx do
    here = machine("studio", places: 0)
    annex = machine("annex", places: 1)
    assert first(ctx.picks, "a", here, [annex], @light) == "annex"
    assert first(ctx.picks, "a", here, [annex], @light) == "annex"
    assert first(ctx.picks, "b", here, [annex], @light) == "studio"

    Picks.drop(ctx.picks, "a")
    assert first(ctx.picks, "b", here, [annex], @light) == "annex"
  end

  test "a busy machine gives its pick to the next one asked", %{picks: picks} do
    here = machine("studio", places: 0)
    [annex, barn] = for name <- ~w(annex barn), do: machine(name, places: 1)
    assert first(picks, "a", here, [annex, barn], @light) == "annex"

    Picks.asks(picks, "a", "barn")
    assert first(picks, "b", here, [annex, barn], @light) == "annex"
    assert first(picks, "c", here, [annex, barn], @light) == "studio"
  end

  test "a start that has its place is not counted twice", %{picks: picks, set: set} do
    # Here one place is left, and the count of places comes to show the first start.
    annex = machine("annex")
    assert first(picks, "a", machine("studio", places: 2), [annex], @light) == "studio"
    Picks.placed(picks, "a")
    set.(2_000)
    later = machine("studio", places: 1, read_at: 2_000)
    assert first(picks, "b", later, [annex], @light) == "studio"
    # That one has no place yet, so the last free one is taken.
    assert first(picks, "c", later, [annex], @light) == "annex"
  end

  test "one machine alone asks nobody, and with nobody to count work stays" do
    here = machine("studio")
    assert [{"studio", _why}] = Picks.choose(:no_such_process, "a", here, [], @heavy)

    full = machine("studio", places: 0)

    assert [{"studio", _why}] =
             Picks.choose(:no_such_process, "a", full, [machine("annex")], @light)
  end
end
