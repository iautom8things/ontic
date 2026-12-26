defmodule OnticWeb.RailDaysTest do
  # How the quiet threads split by day and what Show more may hold back
  # (ontic.web.shell.req.rail_days), over plain rows at a fixed now.
  use ExUnit.Case, async: true

  @moduletag :web_threads

  alias Ontic.Agents.Presence
  alias OnticWeb.RailDays

  @now ~U[2026-12-11 18:00:00Z]

  defp row(slug, days_ago, fields \\ %{}) do
    Map.merge(
      %{slug: slug, presence: :off, last_active_at: DateTime.add(@now, -days_ago, :day)},
      fields
    )
  end

  defp split(rows, opts \\ []) do
    rows
    |> Enum.map(&if(&1[:members], do: {:group, &1}, else: {:row, &1}))
    |> RailDays.split([now: @now] ++ opts)
  end

  defp slugs(days) do
    for day <- days do
      {day.key,
       Enum.map(day.entries, fn
         {:row, row} -> row.slug
         {:group, group} -> group.id
       end)}
    end
  end

  @tag spec: "ontic.web.shell.req.rail_days"
  test "rows sit under Pinned, Today, Yesterday and Earlier, in the order they came" do
    {days, more} =
      split([
        row("old", 4),
        row("now", 0),
        row("kept", 30, %{pinned?: true}),
        row("day", 1),
        row("also-now", 0)
      ])

    assert more == 0
    assert Enum.map(days, & &1.label) == ~w(Pinned Today Yesterday Earlier)

    assert slugs(days) == [
             {"pinned", ["kept"]},
             {"today", ["now", "also-now"]},
             {"yesterday", ["day"]},
             {"earlier", ["old"]}
           ]
  end

  @tag spec: "ontic.web.shell.req.rail_days"
  test "past eight rows wait behind Show more, and what needs the owner never does" do
    quiet = for n <- 1..10, do: row("q#{n}", 3)

    needs = [
      row("waits", 9, %{presence: :waiting, count: 1}),
      row("broke", 9, %{presence: :stuck}),
      row("works", 9, %{presence: :working}),
      row("unread", 9, %{unread?: true}),
      row("asked", 9, %{helpers: [%{slug: "h"}]}),
      row("open", 9)
    ]

    {[earlier], more} = split(quiet ++ needs, open: "open")
    shown = for {:row, row} <- earlier.entries, do: row.slug

    assert more == 10 - RailDays.shown()
    assert Enum.take(shown, 8) == for(n <- 1..8, do: "q#{n}")
    assert Enum.drop(shown, 8) == ~w(waits broke works unread asked open)

    {[all], 0} = split(quiet ++ needs, all?: true)
    assert length(all.entries) == 16
  end

  @tag spec: "ontic.web.shell.req.rail_days"
  test "caps total visible rows at scale while keeping the open thread and urgent rows visible" do
    today = for n <- 1..30, do: row("t#{n}", 0)
    yesterday = for n <- 1..20, do: row("y#{n}", 1)
    pinned = for n <- 1..10, do: row("p#{n}", 5, %{pinned?: true})
    open_row = row("open-old", 12)
    urgent = row("urgent-old", 12, %{presence: :waiting, count: 1})

    {days, more} = split(pinned ++ today ++ yesterday ++ [open_row, urgent], open: "open-old")

    shown =
      for day <- days, {:row, row} <- day.entries, do: row.slug

    assert length(shown) <= RailDays.max_visible()
    assert "open-old" in shown
    assert "urgent-old" in shown
    assert more == 62 - length(shown)

    {all_days, 0} =
      split(pinned ++ today ++ yesterday ++ [open_row, urgent], open: "open-old", all?: true)

    all_shown = for day <- all_days, {:row, row} <- day.entries, do: row.slug
    assert length(all_shown) == 62
  end

  @tag spec: "ontic.web.shell.req.inbox_recency"
  test "a quiet row leaves the inbox after 48 hours, unless something keeps it" do
    hours = fn n -> %{last_active_at: DateTime.add(@now, -n, :hour)} end
    recency = fn row, opts -> Presence.recency(row, [now: @now] ++ opts) end
    old = row("old", 3)

    assert recency.(old, []) == :older
    assert recency.(%{old | presence: :idle}, []) == :older
    assert recency.(row("edge", 0, hours.(48)), []) == :inbox
    assert recency.(row("past", 0, hours.(49)), []) == :older
    assert recency.(row("day", 1), hours: 12) == :older
    assert recency.(old, open: "old") == :inbox
    # Every project starts pinned to the rail, so it keeps no PM in the inbox.
    assert recency.(Map.put(old, :rail_pinned?, true), []) == :older

    for kept <- [
          %{pinned?: true},
          %{unread?: true},
          %{count: 1},
          %{waiting: 1},
          %{presence: :working},
          %{presence: :waiting},
          %{presence: :stuck},
          %{helpers: [%{slug: "h"}]},
          %{delegated_count: 2},
          %{slug: "chief-of-staff"},
          %{threads: [row("fresh", 0)]}
        ],
        do: assert({kept, recency.(Map.merge(old, kept), [])} == {kept, :inbox})

    assert recency.(Map.put(old, :threads, [row("nested", 9)]), []) == :older
    assert recency.(Map.put(old, :threads, [row("nested", 9)]), open: "nested") == :inbox
  end

  @tag spec: "ontic.web.shell.req.inbox_recency"
  test "a worker stuck for over 48 hours is stale unless a hold waits" do
    recency = &Presence.recency(&1, now: @now)

    stuck = fn days, fields ->
      row(
        "bw-1",
        0,
        Map.merge(
          %{ref: "bw-1", presence: :stuck, ended_at: DateTime.add(@now, -days, :day)},
          fields
        )
      )
    end

    assert recency.(stuck.(3, %{})) == :stale_stuck
    assert recency.(stuck.(2, %{})) == :inbox
    assert recency.(stuck.(30, %{count: 1})) == :inbox
    assert recency.(stuck.(30, %{presence: :waiting, count: 1})) == :inbox

    # A row of Presence.threads/1 carries the session itself.
    ended = %{ended_at: DateTime.add(@now, -3, :day)}

    assert recency.(row("bw-2", 0, %{ref: "bw-2", presence: :stuck, session: ended})) ==
             :stale_stuck
  end

  @tag spec: "ontic.web.shell.req.inbox_recency"
  test "entries split by recency in their order, a group by its liveliest member" do
    stale = row("bw-1", 9, %{ref: "bw-1", presence: :stuck})

    entries = [
      {:row, row("b", 0)},
      {:row, row("old", 9)},
      {:row, stale},
      {:row, row("a", 1)},
      {:group, %{id: "live", members: [row("c", 9), row("d", 0)]}},
      {:group, %{id: "stale", members: [row("e", 9), stale]}},
      {:group, %{id: "quiet", members: [row("f", 9)]}}
    ]

    names = fn entries ->
      Enum.map(entries, fn {_kind, entry} -> entry[:slug] || entry.id end)
    end

    split = RailDays.by_recency(entries, now: @now)
    assert names.(split.inbox) == ~w(b a live)
    assert names.(split.older) == ~w(old quiet)
    assert names.(split.stale_stuck) == ~w(bw-1 stale)
    assert RailDays.by_recency([]) == %{inbox: [], older: [], stale_stuck: []}
  end
end
