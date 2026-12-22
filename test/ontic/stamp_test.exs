defmodule Ontic.StampTest do
  # The one stamp helper: the clock alone today, the day for anything else.
  use ExUnit.Case, async: true

  @moduletag :ops

  alias Ontic.Ops.LocalZone
  alias Ontic.Stamp

  # A wall time on homebox's clock, as UTC.
  defp local(date, time) do
    date
    |> DateTime.new!(time, LocalZone.name(), LocalZone)
    |> DateTime.shift_zone!("Etc/UTC", LocalZone)
  end

  # Monday, December 7 2026, at noon on homebox's clock.
  defp now, do: local(~D[2026-12-07], ~T[12:00:00])

  @tag spec: "ontic.web.shell.req.stamps"
  test "deadlines, labels, sentence phrases and spans format consistently on the 24-hour clock" do
    Stamp.configure(%{"zone" => "America/New_York", "clock" => "12"})
    t = ~U[2026-12-07 22:59:59Z]
    reset = ~U[2026-12-09 01:59:59Z]
    assert Stamp.deadline(reset, t) == "1d 3h (Tu 9PM)"
    assert Stamp.deadline(t, t) == "now"
    assert Stamp.deadline(~U[2026-03-08 07:00:00Z], ~U[2026-03-08 06:00:00Z]) == "1h (3AM)"

    Stamp.configure(%{"zone" => "America/New_York"})
    assert Stamp.deadline(reset, t) == "1d 3h (Tu 21:00)"

    # The rest reads the host's own zone, whatever it is.
    Stamp.configure(%{})
    assert Stamp.stamp(local(~D[2026-12-07], ~T[06:41:00]), now()) == "06:41"
    assert Stamp.stamp(local(~D[2026-12-06], ~T[06:41:00]), now()) == "Sun 06:41"
    assert Stamp.stamp(local(~D[2026-11-28], ~T[06:41:00]), now()) == "Nov 28, 06:41"
    assert Stamp.stamp(nil, now()) == ""

    assert Stamp.at(local(~D[2026-12-07], ~T[06:41:00]), now()) == "at 06:41"
    assert Stamp.at(local(~D[2026-12-06], ~T[06:41:00]), now()) == "yesterday at 06:41"
    assert Stamp.at(local(~D[2026-12-08], ~T[04:00:00]), now()) == "tomorrow at 04:00"

    from = local(~D[2026-12-03], ~T[06:41:00])
    assert Stamp.range(from, local(~D[2026-12-03], ~T[07:58:00]), now()) == "Thu 06:41 to 07:58"

    assert Stamp.range(
             local(~D[2026-12-03], ~T[23:10:00]),
             local(~D[2026-12-04], ~T[01:05:00]),
             now()
           ) ==
             "Thu 23:10 to Fri 01:05"
  end

  @tag spec: "ontic.attention.bw_local_dates"
  test "a calendar date keeps the printed day and bw history parses as UTC" do
    assert Stamp.date("2026-12-15", now()) == "Dec 15"
    assert Stamp.date(~D[2026-12-15], ~D[2027-01-01]) == "Dec 15 2026"

    assert {:ok, time} = Stamp.parse_local("2026-12-08 14:55")
    assert time == ~U[2026-12-08 14:55:00Z]

    {_, local_clock} = :calendar.universal_time_to_local_time({{2026, 12, 8}, {14, 55, 0}})
    assert Stamp.clock(time) == Calendar.strftime(Time.from_erl!(local_clock), "%H:%M")
    assert Stamp.parse_local("2026-03-08 02:30") == {:ok, ~U[2026-03-08 02:30:00Z]}
  end
end
