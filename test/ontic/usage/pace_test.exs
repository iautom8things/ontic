defmodule Ontic.Usage.PaceTest do
  use ExUnit.Case, async: true

  @moduletag :ops

  alias Ontic.Usage.Pace

  defp w(window, used, elapsed, state \\ :ok),
    do: %{window: window, used: used, elapsed: elapsed, state: state}

  @tag spec: "ontic.web.shell.req.usage_pace"
  @tag spec: "ontic.web.threads.req.composer_quota"
  test "levels, tones, status words, and composer warnings follow pace thresholds" do
    assert Pace.level(w("7d", 100, 50)) == :used_up
    assert Pace.level(w("7d", 10, 50, :blocked)) == :used_up
    assert Pace.level(w("7d", 80, 90)) == :near
    assert Pace.level(w("7d", 79, 90)) == nil
    assert Pace.level(w("7d", 36, 21)) == :ahead
    assert Pace.level(w("7d", 35, 21)) == nil
    # A ratio would call 7 percent at 3 percent gone 2.3x pace; points do not.
    assert Pace.level(w("7d", 7, 3)) == nil
    assert Pace.level(w("7d", 19, 0)) == nil
    assert Pace.level(w("5h", 0, nil, :inactive)) == nil

    assert Enum.map(
             [w("7d", 100, 0), w("7d", 85, 90), w("7d", 40, 10), w("7d", 10, 10)],
             &Pace.tone/1
           ) ==
             [:stuck, :ink, :ink, :quiet]

    assert Pace.status_words(w("7d", 85, 90)) == "Near limit"
    assert Pace.status_words(w("7d", 40, 10)) == "Ahead of pace"
    assert Pace.status_words(w("7d", 10, 10)) == nil

    assert Pace.warns?(w("5h", 85, 50))
    assert Pace.warns?(w("5h", 100, 50))
    assert Pace.warns?(w("7d", 40, 10))
    refute Pace.warns?(w("5h", 40, 10))
    refute Pace.warns?(w("7d", 30, 40))
  end

  @tag spec: "ontic.web.shell.req.usage_pace"
  test "only a used up window reads 100 percent" do
    for used <- [99.5, 99.6, 99.99] do
      assert Pace.level(w("5h", used, 78)) == :near
      assert Pace.percent(w("5h", used, 78)) == 99
      assert Pace.percent(w("5h", used, 78, :blocked)) == 100
    end

    assert Pace.percent(w("5h", 100.0, 78)) == 100
    assert Pace.percent(w("5h", 98.4, 78)) == 98
    assert Pace.percent(w("5h", 0, nil, :inactive)) == 0
    assert Pace.percent(w("5h", nil, nil, :blocked)) == nil
  end

  @tag spec: "ontic.web.shell.req.usage_pace"
  test "closest ranks urgent windows" do
    windows = [
      a = w("7d", 50, 10),
      b = w("5h", 90, 95),
      c = w("7d", 20, 30),
      d = w("5h", 100, 40),
      e = w("7d", 95, 99),
      f = w("5h", 30, 5)
    ]

    assert Pace.closest_first(windows) == [d, e, b, a, f, c]
    assert Pace.closest(windows) == [d, e, b]
    assert Pace.closest([c]) == []
    assert Pace.worst([c, a]) == :ahead
  end
end
