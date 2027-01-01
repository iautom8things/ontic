defmodule Ontic.Billing.MonthTest do
  use ExUnit.Case, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.billing.month"

  alias Ontic.Billing.Month

  @start ~U[2027-03-01 00:00:00Z]

  defp flat(facts) do
    Map.merge(
      %{billing: :flat, fee: 100.0, extra: extra(0.0), entered: nil, list: 400.0, elapsed: 1.0},
      Map.new(facts)
    )
    |> Month.sum()
  end

  defp extra(usd, outside \\ 0.0), do: %{usd: usd, outside: outside}

  defp adds_up(sum) do
    assert_in_delta sum.fee_so_far + sum.extra, sum.cost + sum.unused + sum.outside, 1.0e-9
    assert_in_delta sum.total, sum.fee_so_far + sum.extra, 1.0e-9
    sum
  end

  test "a closed month splits the fee and the extra use over the counted use" do
    assert %{source: :measured, rate: 0.375, cost: 150.0, unused: +0.0, outside: +0.0} =
             adds_up(flat(extra: extra(50.0)))
  end

  test "a month that runs counts the fee by the time that is over, and extra use in full" do
    assert %{fee: 100.0, fee_so_far: 25.0, cost: 75.0, total: 75.0} =
             adds_up(flat(extra: extra(50.0), elapsed: 0.25))
  end

  test "a plan used less than it costs shows the rest as unused, and no work above its API price" do
    assert %{rate: 1.0, cost: 30.0, unused: 70.0} = adds_up(flat(list: 30.0))
    assert %{rate: nil, cost: +0.0, unused: 100.0} = adds_up(flat(list: 0.0))
  end

  test "extra use that Ontic did not see is outside, and so is what its use cannot explain" do
    assert %{cost: 130.0, outside: 20.0} = adds_up(flat(extra: extra(50.0, 20.0)))

    assert %{rate: 1.0, cost: 40.0, unused: 100.0, outside: 10.0} =
             adds_up(flat(list: 40.0, extra: extra(50.0)))
  end

  test "an entered amount is the whole month, also when nothing was measured" do
    assert %{source: :entered, fee_so_far: 100.0, extra: 60.0, cost: 160.0} =
             adds_up(flat(entered: 160.0, extra: nil, elapsed: 0.5))

    assert %{fee_so_far: 80.0, extra: +0.0, cost: 80.0} = adds_up(flat(entered: 80.0))
    assert %{cost: 400.0, unused: 50.0} = adds_up(flat(entered: 450.0, fee: nil))
  end

  test "without the fee or the extra use nothing is claimed" do
    for facts <- [[extra: nil], [fee: nil], [fee: nil, extra: nil]] do
      assert %{source: :unknown, rate: nil, cost: nil, unused: nil, outside: nil, total: nil} =
               flat(facts)
    end
  end

  test "use billed by the token costs its API price or what was entered, with no limit" do
    metered = &flat(Map.merge(%{billing: :metered, fee: nil, extra: nil}, Map.new(&1)))

    assert %{source: :list, rate: 1.0, cost: 400.0, total: 400.0} = metered.([])
    assert %{source: :entered, rate: 1.5, cost: 600.0} = metered.(entered: 600.0)

    assert %{rate: nil, cost: +0.0, outside: 9.0, total: 9.0} =
             metered.(entered: 9.0, list: 0.0)
  end

  describe "extra/3" do
    @describetag spec: "ontic.billing.outside"

    defp at(hours), do: DateTime.add(@start, hours * 3600)

    test "takes the last reading, and what rose while nothing ran as outside" do
      readings = [{at(30), 35.0}, {at(10), 5.0}, {at(20), 25.0}]

      assert Month.extra(readings, [{at(8), at(9)}, {at(21), at(40)}], @start) ==
               %{usd: 35.0, outside: 20.0}

      assert Month.extra(readings, [{at(0), at(40)}], @start) == %{usd: 35.0, outside: 0.0}
      assert Month.extra(readings, [], @start) == %{usd: 35.0, outside: 35.0}
      assert Month.extra([], [], @start) == nil
    end

    test "a charge can come a quarter of an hour after its turn" do
      readings = [{at(10), 0.0}, {at(20), 5.0}]
      ended = &[{at(9), DateTime.add(at(10), -&1 * 60)}]
      assert %{outside: +0.0} = Month.extra(readings, ended.(10), @start)
      assert %{outside: 5.0} = Month.extra(readings, ended.(20), @start)
    end
  end
end
