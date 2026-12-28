defmodule OnticWeb.StudioTest do
  use ExUnit.Case, async: true

  @moduletag :web_pages

  alias OnticWeb.Studio

  describe "range/2" do
    test "leaves room for a hidden effect when nothing differed" do
      assert {-16, 16} = Studio.range({20, 20}, {20, 20})
    end

    test "stays clear of zero for a wide gap" do
      assert {low, high} = Studio.range({6, 20}, {18, 20})
      assert low > 0 and high < 100
    end

    test "is unknown before both sides have a score" do
      assert nil == Studio.range({0, 0}, {3, 4})
    end
  end

  test "no difference still names what could hide, on both sides" do
    assert "It could still cost up to 16 points or gain up to 16." =
             Studio.hidden(:no_difference_seen, {-16, 16})
  end

  test "the same steps stand beside each other and the rest apart, whatever the clock says" do
    step = &%{kind: :call, title: &1, at: &2}
    left = [step.("a", 1), step.("b", 2), step.("d", 9)]
    right = [step.("a", 50), step.("c", 51), step.("x", 52), step.("d", 53)]

    assert [
             {:both, %{title: "a"}, %{title: "a"}},
             {:apart, %{title: "b"}, %{title: "c"}},
             {:apart, nil, %{title: "x"}},
             {:both, %{title: "d"}, %{title: "d"}}
           ] = Studio.beside(left, right)
  end

  test "a trend moves only beyond chance, and never across a changed set of tasks" do
    points = [
      %{set: 1, count: {61, 100}},
      %{set: 1, count: {66, 100}},
      %{set: 1, count: {90, 100}},
      %{set: 2, count: {40, 100}}
    ]

    assert [nil, :same, :up, nil] = points |> Studio.moves() |> Enum.map(& &1.moved)
  end

  test "a long title ends after a whole word" do
    line =
      "When you give code that you did not run, end with a line that starts with \"Not checked:\"."

    assert Studio.title("", line) ==
             "When you give code that you did not run, end with a line that starts with \"Not…"
  end

  test "times are compared on one machine only" do
    assert Studio.timed?(%{machine: "one"}, %{machine: "one"})
    refute Studio.timed?(%{machine: "one"}, %{machine: "two"})
  end
end
