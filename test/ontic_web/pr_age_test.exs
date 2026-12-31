defmodule OnticWeb.PrAgeTest do
  # How long ago a pull request reached its state, in the words of every list.
  use ExUnit.Case, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.pr_state_age"

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias Ontic.Stamp
  alias OnticWeb.Components.PrComponents
  alias OnticWeb.PrAge

  @now ~U[2026-12-31 18:00:00Z]

  defp merged(seconds),
    do: %{word: "Merged", at: DateTime.add(@now, -seconds, :second), lasts?: false}

  test "minutes under an hour, hours under a day, days under a week, then the date" do
    minute = 60
    hour = 60 * minute
    day = 24 * hour

    for {ago, short, words} <- [
          {-30, "now", "Merged just now, "},
          {59, "now", "Merged just now, "},
          {minute, "1m", "Merged 1 minute ago, "},
          {hour - 1, "59m", "Merged 59 minutes ago, "},
          {hour, "1h", "Merged 1 hour ago, "},
          {day - 1, "23h", "Merged 23 hours ago, "},
          {day, "1d", "Merged 1 day ago, "},
          {7 * day - 1, "6d", "Merged 6 days ago, "},
          {22 * day, "Dec 9", "Merged "}
        ] do
      since = merged(ago)
      assert PrAge.short(since, @now) == short
      assert PrAge.full(since, @now) == words <> PrAge.exact(since, @now)
    end

    blocked = &%{merged(&1) | word: "Blocked", lasts?: true}
    clock = &Stamp.clock(merged(&1).at)
    assert PrAge.full(blocked.(5), @now) == "Blocked since #{clock.(5)}"
    assert PrAge.full(blocked.(hour), @now) == "Blocked for 1 hour, since #{clock.(hour)}"
    assert PrAge.still(blocked.(hour)) == "Blocked since #{Stamp.exact(blocked.(hour).at)}"

    assert PrAge.exact(merged(minute), @now) == Stamp.clock(merged(minute).at)
    assert PrAge.exact(merged(3 * day), @now) == Stamp.exact(merged(3 * day).at)
  end

  test "merged and closed have GitHub's time, else that of the watch that saw it first" do
    at = &DateTime.add(@now, &1, :minute)

    watches = [
      %{status: :merged, state_changed_at: at.(-4)},
      %{status: :merged, state_changed_at: at.(-6)},
      %{status: :merged, state_changed_at: nil},
      %{status: :stopped, state_changed_at: at.(-90)}
    ]

    of = fn code, watches -> PrAge.of(%{code: code, words: "Merged"}, hd(watches), watches) end
    assert of.(:merged, watches) == merged(6 * 60)
    assert of.(:closed, watches) == nil

    for code <- [:conflict, :running, :draft, :stopped], do: assert(of.(code, watches) == nil)

    told = %{status: :merged, state_changed_at: at.(-1), details: times("merged", at.(-9))}
    assert of.(:merged, watches ++ [told]) == merged(9 * 60)
  end

  test "an open one has GitHub's time from the newest read, or the first look at its state" do
    at = &DateTime.add(@now, &1, :minute)
    watch = &%{status: :active, details: times(&1, &2)}
    since = &PrAge.of(%{code: &1, words: "Said"}, hd(&2), &2)

    assert %{word: "Said", lasts?: true} =
             said = since.(:running, [watch.("running", at.(-3)), watch.("running", at.(-8))])

    assert said.at == at.(-3)

    blocked = [watch.("blocked", at.(-3)), watch.("blocked", at.(-8))]
    assert since.(:blocked, blocked).at == at.(-8)
    # One that ended says nothing of now, and one that found it blocked knows no begin.
    assert since.(:blocked, [hd(blocked), %{List.last(blocked) | status: :stopped}]).at == at.(-3)
    assert since.(:blocked, [watch.("blocked", nil) | blocked]) == nil
    assert since.(:conflict, blocked) == nil
  end

  defp times(code, at), do: %{"times" => %{code => at && DateTime.to_iso8601(at)}}

  test "the row has the short words, and the full ones in its title and for screen readers" do
    since = %{merged(0) | at: DateTime.add(DateTime.utc_now(), -390, :second)}
    html = render_component(&PrComponents.state_age/1, id: "age", since: since)
    assert html =~ ~s(aria-hidden="true">6m<)
    assert html =~ ~s(title="Merged 6 minutes ago, )
    assert html =~ ~r/sr-only">Merged 6 minutes ago, /
    assert render_component(&PrComponents.state_age/1, id: "age", since: nil) == ""
  end
end
