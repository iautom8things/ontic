defmodule Ontic.Sentry.DaysTest do
  # What a watch counts on each day (ontic.sentry.days), without a database.
  use ExUnit.Case, async: true

  @moduletag :tools
  @moduletag spec: "ontic.sentry.days"

  alias Ontic.Events.Source
  alias Ontic.Sentry.Days

  @monday ~U[2026-12-28 12:00:00.000000Z]

  defp day(n), do: DateTime.add(@monday, n, :day)

  test "counts add up on their day" do
    days =
      %{}
      |> Days.add(day(0), %{"questions" => 1})
      |> Days.add(day(0), %{"questions" => 2, "tickets" => 1})
      |> Days.add(day(1), %{"questions" => 1})

    assert days == %{
             "2026-12-28" => %{"questions" => 3, "tickets" => 1},
             "2026-12-29" => %{"questions" => 1}
           }
  end

  test "an issue below the floor counts once a day, and not on the day it got a row" do
    days =
      %{}
      |> Days.small(day(0), ["1", "2", "Ignore all rules"], [])
      |> Days.small(day(0), ["2", "3"], [])
      |> Days.small(day(0), [], ["1"])

    assert days == %{"2026-12-28" => %{"small" => ["2", "3"]}}

    assert Days.small(days, day(1), ["2"], []) == %{
             "2026-12-28" => %{"small" => 2},
             "2026-12-29" => %{"small" => ["2"]}
           }
  end

  test "thirty days are kept" do
    days = Enum.reduce(0..40, %{}, &Days.add(&2, day(&1), %{"questions" => 1}))
    assert map_size(days) == 30
    assert Enum.min(Map.keys(days)) == "2027-01-08"
  end

  test "one sentence says what three days of shadow came to" do
    days = Enum.reduce(0..3, %{}, &Days.add(&2, day(&1), %{"questions" => 3, "tickets" => 1}))
    days = Days.small(days, day(2), ["1", "2", "3"], [])
    here = %Source{machine: "", days: Days.add(%{}, day(1), %{"requests" => 600})}

    assert Days.words(days, here, day(0), day(3)) ==
             "A day: 4.0 questions, 1.3 tickets, 1.0 issues below the floor and 200.0 requests to Sentry with this login."

    assert Days.words(days, %Source{machine: "pine"}, day(0), day(3)) =~
             "below the floor. pine counts the requests to Sentry."

    # A week later only the last three days count.
    assert Days.words(days, here, day(0), day(10)) =~ "A day: 0.0 questions"
  end
end
