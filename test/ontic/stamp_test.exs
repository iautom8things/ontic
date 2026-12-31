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

  @tag spec: "ontic.web.shell.req.schedules_page"
  test "two zones have the same clock only when they agree through the whole year" do
    winter = ~U[2026-12-29 10:00:00Z]

    for {a, b, same?} <- [
          {"Etc/UTC", "UTC", true},
          {"America/New_York", "US/Eastern", true},
          {LocalZone.name(), LocalZone.name(), true},
          # Same in winter, an hour apart in summer.
          {"Etc/UTC", "Europe/London", false},
          {"America/Phoenix", "America/Denver", false},
          {"Europe/Paris", "Asia/Tokyo", false}
        ],
        do: assert(Stamp.same_clock?(a, b, winter) == same?, "#{a} and #{b}")
  end

  @tag spec: "ontic.web.shell.req.stamps"
  test "a task has the clock of the process that started it, and a job the host's" do
    clock = fn -> Stamp.preferences() end
    beside = fn -> Task.await(Task.async(fn -> Task.await(Task.async(clock)) end)) end
    host = beside.()
    assert host == %{choice: nil, zone: nil, twelve?: true}

    Stamp.configure(%{"browser_zone" => "Asia/Tokyo", "clock" => "24"})
    assert %{zone: "Asia/Tokyo", twelve?: false} = beside.()

    # The page can be gone before its read is done.
    {gone, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^gone, _why}

    late =
      Task.async(fn ->
        Process.put(:"$callers", [gone])
        clock.()
      end)

    assert Task.await(late) == host
  end

  @tag spec: "ontic.web.shell.req.stamps"
  test "deadlines, labels, sentence phrases and spans format consistently, on 12 hours unless they picked 24" do
    Stamp.configure(%{"zone" => "America/New_York", "clock" => nil})
    t = ~U[2026-12-07 22:59:59Z]
    reset = ~U[2026-12-09 01:59:59Z]
    assert Stamp.deadline(reset, t) == "1d 3h (Tu 9PM)"
    assert Stamp.deadline(t, t) == "now"
    assert Stamp.deadline(~U[2026-03-08 07:00:00Z], ~U[2026-03-08 06:00:00Z]) == "1h (3AM)"

    Stamp.configure(%{"zone" => "America/New_York", "clock" => "24"})
    assert Stamp.deadline(reset, t) == "1d 3h (Tu 21:00)"

    # The rest reads the host's own zone, whatever it is.
    Stamp.configure(%{"clock" => "24"})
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

    # Before a browser said anything, as in a job, and for who never picked.
    for sent <- [nil, %{}, %{"clock" => "12"}] do
      if sent, do: Stamp.configure(sent), else: Process.delete(Stamp)
      assert Stamp.stamp(local(~D[2026-12-07], ~T[18:41:00]), now()) == "6:41\u00A0PM"
      assert Stamp.stamp(local(~D[2026-11-28], ~T[06:41:00]), now()) == "Nov 28, 6:41\u00A0AM"
      assert Stamp.at(local(~D[2026-12-06], ~T[00:05:00]), now()) == "yesterday at 12:05\u00A0AM"
      assert Stamp.wall("09:00") == "9:00\u00A0AM"

      # A span says AM or PM once when both ends share it.
      assert Stamp.range(from, local(~D[2026-12-03], ~T[07:58:00]), now()) ==
               "Thu 6:41 to 7:58\u00A0AM"

      assert Stamp.range(from, local(~D[2026-12-03], ~T[13:05:00]), now()) ==
               "Thu 6:41\u00A0AM to 1:05\u00A0PM"
    end
  end

  @tag spec: "ontic.web.shell.req.stamps"
  test "a time as people say it goes from minutes to the day's name to the date" do
    ago = fn date, time -> date |> local(time) |> Stamp.ago(now()) end

    for {clock, four, half, late, exact} <- [
          {"12", "4\u00A0PM", "8:30\u00A0AM", "11:30\u00A0PM", "Mon, Dec 7 2026, 8:10\u00A0AM"},
          {"24", "16:00", "08:30", "23:30", "Mon, Dec 7 2026, 08:10"}
        ] do
      Stamp.configure(%{"clock" => clock})
      assert Stamp.ago(DateTime.add(now(), -20), now()) == "just now"
      # Another machine's clock may run a little ahead.
      assert Stamp.ago(DateTime.add(now(), 90), now()) == "just now"
      assert ago.(~D[2026-12-07], ~T[11:59:00]) == "1 minute ago"
      assert ago.(~D[2026-12-07], ~T[11:40:00]) == "20 minutes ago"
      assert ago.(~D[2026-12-07], ~T[11:00:00]) == "1 hour ago"
      assert ago.(~D[2026-12-07], ~T[07:10:00]) == "4 hours ago"
      assert ago.(~D[2026-12-06], ~T[15:50:00]) == "Yesterday at " <> four
      assert ago.(~D[2026-12-05], ~T[08:20:00]) == "Saturday at " <> half
      # Rounding never moves it to another day.
      assert ago.(~D[2026-12-01], ~T[23:55:00]) == "Tuesday at " <> late
      assert ago.(~D[2026-11-30], ~T[16:00:00]) == "Nov 30"
      assert ago.(~D[2025-12-09], ~T[16:00:00]) == "Dec 9 2025"
      assert Stamp.exact(local(~D[2026-12-07], ~T[08:10:00])) == exact
    end

    # Late in the evening is minutes ago just after midnight.
    night = local(~D[2026-12-07], ~T[00:10:00])
    assert Stamp.ago(local(~D[2026-12-06], ~T[23:50:00]), night) == "20 minutes ago"
    assert Stamp.ago(nil) == ""
    assert Stamp.exact(nil) == ""
  end

  @tag spec: "ontic.attention.bw_local_dates"
  test "a calendar date keeps the printed day and bw history parses as UTC" do
    assert Stamp.date("2026-12-15", now()) == "Dec 15"
    assert Stamp.date(~D[2026-12-15], ~D[2027-01-01]) == "Dec 15 2026"

    assert {:ok, time} = Stamp.parse_local("2026-12-08 14:55")
    assert time == ~U[2026-12-08 14:55:00Z]

    {_, local_clock} = :calendar.universal_time_to_local_time({{2026, 12, 8}, {14, 55, 0}})
    assert Stamp.clock(time) == Calendar.strftime(Time.from_erl!(local_clock), "%-I:%M\u00A0%p")
    assert Stamp.parse_local("2026-03-08 02:30") == {:ok, ~U[2026-03-08 02:30:00Z]}
  end
end
