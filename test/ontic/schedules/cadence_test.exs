defmodule Ontic.Schedules.CadenceTest do
  # A routine's cadence reads on the wall clock across daylight saving
  # time, refuses anything faster than hourly, and reads back as words
  # (ontic.schedules.req.wall_clock).
  use ExUnit.Case, async: true

  @moduletag :runtime

  alias Ontic.Schedules.Cadence

  defmodule Eastern do
    # America/New_York for 2026 alone: EDT from 2026-03-08 07:00Z to
    # 2026-11-01 06:00Z, so the test reads the same on any host.
    @behaviour Calendar.TimeZoneDatabase

    @zone "America/New_York"
    @utc %{utc_offset: 0, std_offset: 0, zone_abbr: "UTC"}
    @est %{utc_offset: -18_000, std_offset: 0, zone_abbr: "EST"}
    @edt %{utc_offset: -18_000, std_offset: 3_600, zone_abbr: "EDT"}
    @spring_utc ~N[2026-03-08 07:00:00]
    @fall_utc ~N[2026-11-01 06:00:00]

    @impl Calendar.TimeZoneDatabase
    def time_zone_period_from_utc_iso_days(_days, "Etc/UTC"), do: {:ok, @utc}

    def time_zone_period_from_utc_iso_days(days, @zone) do
      {y, mo, d, h, mi, s, _us} = Calendar.ISO.naive_datetime_from_iso_days(days)
      {:ok, utc} = NaiveDateTime.new(y, mo, d, h, mi, s)
      {:ok, if(dst?(utc), do: @edt, else: @est)}
    end

    def time_zone_period_from_utc_iso_days(_days, _zone), do: {:error, :time_zone_not_found}

    @impl Calendar.TimeZoneDatabase
    def time_zone_periods_from_wall_datetime(_naive, "Etc/UTC"), do: {:ok, @utc}

    def time_zone_periods_from_wall_datetime(wall, @zone) do
      cond do
        between?(wall, ~N[2026-03-08 02:00:00], ~N[2026-03-08 03:00:00]) ->
          {:gap, {@est, ~N[2026-03-08 02:00:00]}, {@edt, ~N[2026-03-08 03:00:00]}}

        between?(wall, ~N[2026-11-01 01:00:00], ~N[2026-11-01 02:00:00]) ->
          {:ambiguous, @edt, @est}

        between?(wall, ~N[2026-03-08 03:00:00], ~N[2026-11-01 01:00:00]) ->
          {:ok, @edt}

        true ->
          {:ok, @est}
      end
    end

    def time_zone_periods_from_wall_datetime(_naive, _zone), do: {:error, :time_zone_not_found}

    defp dst?(utc), do: between?(utc, @spring_utc, @fall_utc)

    defp between?(at, from, to),
      do: NaiveDateTime.compare(at, from) != :lt and NaiveDateTime.compare(at, to) == :lt
  end

  @ny [zone: "America/New_York", db: Eastern]

  @tag spec: "ontic.schedules.req.wall_clock"
  test "a skipped wall time runs just after the gap, and a repeated one runs once" do
    # 02:30 does not exist on 2026-03-08: it runs at 03:00 EDT, 07:00Z.
    assert Cadence.next("30 2 * * *", ~U[2026-03-08 05:00:00Z], @ny) == ~U[2026-03-08 07:00:00Z]

    # 01:30 happens twice on 2026-11-01: the first, EDT, is 05:30Z.
    assert Cadence.next_n("30 1 * * *", 2, ~U[2026-11-01 04:00:00Z], @ny) == [
             ~U[2026-11-01 05:30:00Z],
             ~U[2026-11-02 06:30:00Z]
           ]
  end

  @tag spec: "ontic.schedules.req.frequency_floor"
  test "a routine runs at most once every 5 minutes, and a bad expression says so in words" do
    now = ~U[2026-03-06 14:00:00Z]
    assert :ok = Cadence.check("0 * * * *", now, @ny)
    assert :ok = Cadence.check("30 8 * * 1-5", now, @ny)
    assert :ok = Cadence.check("*/5 * * * *", now, @ny)
    assert :ok = Cadence.check("0,30 9 * * *", now, @ny)

    # The day before the spring change an hourly routine still saves,
    # though its local runs crowd around the skipped hour.
    assert :ok = Cadence.check("15 * * * *", ~U[2026-03-07 14:00:00Z], @ny)

    assert {:error, "A routine runs at most once every 5 minutes." <> _} =
             Cadence.check("* * * * *", now)

    assert {:error, "A routine runs at most once every 5 minutes." <> _} =
             Cadence.check("*/4 * * * *", now)

    assert {:error, "That schedule does not read" <> _} = Cadence.check("@reboot")
    assert {:error, "That schedule does not read" <> _} = Cadence.check("61 8 * * *")
    assert {:error, "That schedule does not read" <> _} = Cadence.check("every morning")
  end

  @tag spec: "ontic.schedules.req.frequency_floor"
  test "a day that never comes is refused in words, and a rare one is not" do
    for cron <- ["0 0 30 2 *", "0 9 31 4,6,9,11 *", "0 0 30-31 FEB 1"] do
      assert {:error, "That schedule never comes" <> _ = message} = Cadence.check(cron)
      assert Cadence.next(cron, ~U[2026-03-06 14:00:00Z]) == {:error, message}
    end

    # The next Monday that is February 29 comes in 2044.
    now = ~U[2026-03-06 14:00:00Z]
    assert :ok = Cadence.check("0 0 29 2 1", now)
    assert Cadence.next("0 0 29 2 1", now, zone: "Etc/UTC") == ~U[2044-02-29 00:00:00Z]

    # Each field has to read for that sentence.
    assert {:error, "That schedule does not read" <> _} = Cadence.check("61 0 30 2 *")
  end

  @tag spec: "ontic.schedules.req.wall_clock"
  test "presets read back from the expression and say themselves in words" do
    assert Cadence.phrase("30 8 * * *") == "Daily at 08:30"
    assert Cadence.phrase("30  8 * * 1-5") == "Weekdays at 08:30"
    assert Cadence.phrase("0 16 * * 5") == "Fridays at 16:00"
    assert Cadence.phrase("0 16 * * 7") == "Sundays at 16:00"
    assert Cadence.phrase("15 * * * *") == "Every hour at :15"
    assert Cadence.phrase("0 9 1 * *") == "Custom schedule"

    for preset <- [{:daily, 9, 0}, {:weekdays, 8, 30}, {:weekly, 5, 16, 0}, {:hourly, 15}] do
      assert preset |> Cadence.cron() |> Cadence.preset() == preset
    end
  end
end
