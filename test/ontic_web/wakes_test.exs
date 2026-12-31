defmodule OnticWeb.WakesTest do
  # What will wake an agent, in words, and one icon for each meaning
  # (ontic.web.shell.req.icon_meanings).
  use ExUnit.Case, async: true

  alias Ontic.{Icons, Stamp}
  alias OnticWeb.Wakes

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.icon_meanings"
  @now ~U[2026-12-31 12:00:00.000000Z]
  @later ~U[2026-12-31 13:35:00.000000Z]

  defp title(guard), do: Wakes.title(guard, @now)

  test "the next time comes first, then what wakes it" do
    guard = %{active_watches: 1, routines: 2, pr_watches: 1, next_run_at: @later}

    assert title(guard) ==
             "Wakes #{Stamp.at(@later, @now)} · 1 timer, 2 routines, 1 pull request"
  end

  test "without a time it says what it waits for" do
    assert title(%{pr_watches: 1}) == "Wakes when the PR changes · 1 pull request"
    assert title(%{pr_watches: 2}) == "Wakes when one of its PRs changes · 2 pull requests"
    assert title(%{active_watches: 1, next_run_at: @now}) == "Wakes soon · 1 timer"
    assert title(%{held_watches: 1}) == "Wakes by itself · 1 timer"
  end

  test "a paused timer promises no wake" do
    assert title(%{paused_watches: 1}) == "Timer paused · 1 timer"
    assert title(%{paused_watches: 1, pr_watches: 1}) =~ "Wakes when the PR changes"
  end

  test "nothing that wakes it, no words" do
    assert title(nil) == nil
    assert title(%{active_watches: 0, routines: nil, next_run_at: nil}) == nil
  end

  test "a linked row knows the count alone" do
    assert title(%{count: 2}) == "Wakes by itself · 2 timers, routines or pull requests"
  end

  test "no two meanings share an icon" do
    names = for m <- ~w(wakes snooze wake_now queued time pin unpin)a, do: Icons.of(m)
    assert names == Enum.uniq(names)
  end
end
