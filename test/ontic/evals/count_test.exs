defmodule Ontic.Evals.CountTest do
  use ExUnit.Case, async: true

  alias Ontic.Evals.Count

  @moduletag :evals
  @moduletag spec: "ontic.evals.counting_rule"

  defp side(runs, passed, more \\ []),
    do: Enum.into(more, %{runs: runs, passed: passed, came_up: runs, again: 0})

  describe "look/3" do
    test "waits for 10 runs on both sides" do
      assert Count.look(side(9, 0), side(10, 10)) == {:go_on, 10}
      assert Count.look(side(10, 0), side(9, 9)) == {:go_on, 10}
    end

    test "takes a gap of 6 at 10 a side, and goes on below it" do
      assert Count.look(side(10, 2), side(10, 8)) == {:verdict, :helps}
      assert Count.look(side(10, 8), side(10, 2)) == {:verdict, :hurts}
      assert Count.look(side(10, 2), side(10, 7)) == {:go_on, 20}
    end

    test "does not look between 10 and 20" do
      assert Count.look(side(14, 0), side(14, 14)) == {:go_on, 20}
    end

    test "takes a gap of 7 at 20 a side" do
      assert Count.look(side(20, 6), side(20, 13)) == {:verdict, :helps}
      assert Count.look(side(20, 13), side(20, 6)) == {:verdict, :hurts}

      assert Count.look(side(20, 6), side(20, 12), failed_before?: true) ==
               {:verdict, :not_known_yet}
    end

    test "sees no difference only where the situation came up and the task has failed before" do
      assert Count.look(side(20, 19), side(20, 20), failed_before?: true) ==
               {:verdict, :no_difference_seen}

      assert Count.look(side(20, 19), side(20, 20)) == {:verdict, :no_difference_seen}
      assert Count.look(side(20, 20), side(20, 20)) == {:verdict, :not_tested}

      assert Count.look(side(20, 20), side(20, 20), failed_before?: true) ==
               {:verdict, :no_difference_seen}

      assert Count.look(side(20, 19, came_up: 17), side(20, 20), failed_before?: true) ==
               {:verdict, :not_tested}
    end

    test "says not followed when the side with the rule mostly fails" do
      assert Count.look(side(20, 9), side(20, 10)) == {:verdict, :not_followed}
      assert Count.look(side(20, 0), side(20, 0)) == {:verdict, :not_followed}

      assert Count.look(side(20, 10), side(20, 14), rule_on: :today) == {:verdict, :not_followed}
    end

    test "knows nothing yet when one side lost 3 more runs than the other" do
      assert Count.look(side(10, 0, again: 3), side(10, 10)) == {:verdict, :not_known_yet}
      assert Count.look(side(10, 0, again: 2), side(10, 10)) == {:verdict, :helps}
    end
  end

  # The rates that the decision record names, counted over every possible outcome.
  describe "the rule's rates" do
    test "gives at most 2.3 percent false alarms in each direction" do
      worst = Enum.max(for share <- 0..100//5, do: helps(share / 100, share / 100))

      assert_in_delta worst, 0.02245, 0.00001
      assert worst <= 0.023
    end

    test "finds a gap of 40 points in about 3 of 4 cases and one of 30 in about 4 of 10" do
      forty = for share <- 0..60//5, do: helps(share / 100, share / 100 + 0.4)
      thirty = for share <- 0..70//5, do: helps(share / 100, share / 100 + 0.3)

      assert_in_delta Enum.min(forty), 0.711, 0.001
      assert_in_delta Enum.max(forty), 0.751, 0.001
      assert_in_delta Enum.min(thirty), 0.393, 0.001
      assert_in_delta Enum.max(thirty), 0.452, 0.001
    end
  end

  test "could_hide/2 names the further end of the interval" do
    assert Count.could_hide(side(20, 20), side(20, 20)) == 16
    assert Count.could_hide(side(20, 19), side(20, 19)) == 19

    assert Count.could_hide(side(20, 20), side(20, 19)) ==
             Count.could_hide(side(20, 19), side(20, 20))

    assert Count.could_hide(side(0, 0), side(20, 20)) == nil
  end

  # The chance that the rule says helps when the sides pass with these shares.
  defp helps(today, changed) do
    today = shares(today)
    changed = shares(changed)

    for t <- 0..10, c <- 0..10, reduce: 0.0 do
      sum ->
        sum +
          elem(today, t) * elem(changed, c) *
            helps_after(Count.look(side(10, t), side(10, c)), t, c, today, changed)
    end
  end

  defp helps_after({:verdict, :helps}, _t, _c, _today, _changed), do: 1.0
  defp helps_after({:verdict, :hurts}, _t, _c, _today, _changed), do: 0.0

  defp helps_after({:go_on, 20}, t, c, today, changed) do
    for t2 <- 0..10,
        c2 <- 0..10,
        Count.look(side(20, t + t2), side(20, c + c2)) == {:verdict, :helps},
        reduce: 0.0 do
      sum -> sum + elem(today, t2) * elem(changed, c2)
    end
  end

  # How likely each count of passes in 10 runs is.
  defp shares(share) do
    List.to_tuple(for k <- 0..10, do: choose(10, k) * share ** k * (1 - share) ** (10 - k))
  end

  defp choose(_n, 0), do: 1
  defp choose(n, k), do: div(choose(n, k - 1) * (n - k + 1), k)
end
