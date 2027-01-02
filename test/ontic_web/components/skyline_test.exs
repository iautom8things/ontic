defmodule OnticWeb.SkylineTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias OnticWeb.{RailList, ShellComponents, Skyline}

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.skyline"

  @now ~U[2026-12-09 12:00:00Z]

  defp row(done, attrs \\ %{}) do
    Map.merge(
      %{
        slug: "ledger",
        label: "Ledger",
        ref: nil,
        sub: nil,
        path: "/chat/ledger",
        mark: :template,
        presence: :idle,
        harness: :claude,
        count: 0,
        helpers: [],
        last_active_at: @now,
        created_at: @now,
        done: done
      },
      attrs
    )
  end

  defp picture(row, attrs \\ []) do
    (&ShellComponents.thread_row/1)
    |> render_component([row: row, id: "row", link: [navigate: row.path]] ++ attrs)
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-skyline]")
  end

  defp bars(picture) do
    rects = LazyHTML.query(picture, "rect")
    Enum.zip(LazyHTML.attribute(rects, "x"), Enum.drop(LazyHTML.attribute(rects, "height"), 1))
  end

  test "the color says how much, and the words say it too" do
    for {day, level, word} <- [
          {1, "1", "A little"},
          {5, "1", "A little"},
          {6, "2", "Steady"},
          {14, "2", "Steady"},
          {15, "3", "Busy"},
          {39, "3", "Busy"},
          {40, "4", "Very busy"}
        ] do
      picture = picture(row(%{day: day, parts: [0, 0, 0, 0, 0, 0, 0, day]}))
      assert LazyHTML.attribute(picture, "data-skyline") == [level]
      words = "#{day} finished in the last 24 hours. #{word}."
      assert LazyHTML.attribute(picture, "aria-label") == [words]
      assert LazyHTML.attribute(picture, "data-tip") == [words]
    end
  end

  test "a bar is the root of its count on the list's scale, and an empty part has none" do
    row = row(%{day: 21, parts: [1, 0, 0, 0, 4, 0, 16, 0]})

    assert bars(picture(Skyline.put_peak(row, %{peak: 16}))) == [
             {"0", "3"},
             {"24", "7"},
             {"36", "13"}
           ]

    assert bars(picture(Skyline.put_peak(row, %{peak: 64}))) == [
             {"0", "3"},
             {"24", "3"},
             {"36", "7"}
           ]

    # More than the held scale ends at the top.
    assert {"36", "13"} in bars(picture(Skyline.put_peak(row, %{peak: 4})))
  end

  test "nothing finished draws nothing, and an older machine's row draws its level alone" do
    assert Enum.empty?(picture(row(nil)))
    assert Enum.empty?(picture(row(%{day: 0, parts: List.duplicate(0, 8)})))

    old = picture(row(%{day: 20, parts: nil}, %{instance: "annex"}), instance: "annex")
    assert LazyHTML.attribute(old, "data-skyline") == ["3"]
    assert old |> LazyHTML.query("rect") |> Enum.count() == 1
  end

  test "a row that waits, works or has a count draws it as well" do
    done = %{day: 6, parts: [0, 0, 0, 0, 0, 0, 5, 1]}

    for attrs <- [
          %{presence: :waiting, count: 2, sub: "Waiting on you"},
          %{presence: :working, sub: "Working", ref: "wren-1"},
          %{guard_count: 1},
          %{tokens: 120_000}
        ],
        size <- [32, 40] do
      assert Enum.count(picture(row(done, attrs), size: size)) == 1
    end
  end

  test "the picture stands in the row itself and gives it no second line" do
    html =
      (&ShellComponents.thread_row/1)
      |> render_component(
        row: row(%{day: 1, parts: [0, 0, 0, 0, 0, 0, 0, 1]}),
        id: "row",
        link: [navigate: "/chat/ledger"],
        size: 32
      )
      |> LazyHTML.from_fragment()

    assert Enum.count(LazyHTML.query(html, "#row[data-one-line] > [data-skyline]")) == 1
    assert Enum.count(LazyHTML.query(html, "#row[data-one-line] > [data-meta]")) == 1
  end

  test "the scale holds for ten minutes, then follows the rows" do
    done = &[%{day: &1, parts: [0, 0, 0, 0, 0, 0, 0, &1]}, nil, %{day: 9, parts: nil}]

    assert Skyline.hold(nil, [nil], @now) == nil
    held = Skyline.hold(nil, done.(4), @now)
    assert held.peak == 4
    assert Skyline.hold(held, done.(30), DateTime.add(@now, 9, :minute)) == held
    assert Skyline.hold(held, done.(30), DateTime.add(@now, 10, :minute)).peak == 30
  end

  test "another machine's rows share the scale, and under a focus they do not" do
    groups = %{"quiet" => [row(%{day: 2, parts: [2, 0, 0, 0, 0, 0, 0, 0]})]}
    agents = [%{completed_3h: [0, 0, 0, 0, 0, 0, 0, 7]}, %{completed_3h: nil}]

    assert RailList.scale(nil, groups, agents, :all).peak == 7
    assert RailList.scale(nil, groups, agents, :work).peak == 2
  end
end
