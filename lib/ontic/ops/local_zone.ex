defmodule Ontic.Ops.LocalZone do
  @moduledoc """
  A time zone database that knows two zones: Etc/UTC, and the host's own, named
  after the /etc/localtime link (America/New_York, say). Local offsets come
  from the OS through Erlang's `:calendar`, so daylight saving time is right
  without a tz dependency. Oban's cron reads it to run `Ontic.Jobs.Backup` at
  03:30 local time (config/runtime.exs). Every other zone is unknown, as with
  `Calendar.UTCOnlyTimeZoneDatabase`.
  """

  @behaviour Calendar.TimeZoneDatabase

  @doc """
  The OS's zone name, or "localtime" when /etc/localtime is not a link.
  The first call reads the link and keeps the name in :persistent_term, so
  the clock helpers every page render calls never wait on Erlang's file
  server. A zone change on the OS takes a restart to show.
  """
  @spec name() :: String.t()
  def name do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        name = read_name()
        :persistent_term.put(__MODULE__, name)
        name

      name ->
        name
    end
  end

  defp read_name do
    case File.read_link("/etc/localtime") do
      {:ok, target} -> target |> String.split("zoneinfo/") |> List.last()
      {:error, _reason} -> "localtime"
    end
  end

  @utc %{utc_offset: 0, std_offset: 0, zone_abbr: "UTC"}

  @impl Calendar.TimeZoneDatabase
  def time_zone_period_from_utc_iso_days(_iso_days, "Etc/UTC"), do: {:ok, @utc}

  def time_zone_period_from_utc_iso_days(iso_days, zone) do
    if zone == name() do
      {year, month, day, hour, minute, second, _micro} =
        Calendar.ISO.naive_datetime_from_iso_days(iso_days)

      {:ok, period_at({{year, month, day}, {hour, minute, second}})}
    else
      {:error, :time_zone_not_found}
    end
  end

  @impl Calendar.TimeZoneDatabase
  def time_zone_periods_from_wall_datetime(_naive, "Etc/UTC"), do: {:ok, @utc}

  def time_zone_periods_from_wall_datetime(naive, zone) do
    if zone == name() do
      wall = NaiveDateTime.to_erl(naive)

      case :calendar.local_time_to_universal_time_dst(wall) do
        [utc] ->
          {:ok, period_at(utc)}

        [first, second] ->
          {:ambiguous, period_at(first), period_at(second)}

        [] ->
          gap(naive)
      end
    else
      {:error, :time_zone_not_found}
    end
  end

  # A wall time the clocks skip. Each side's limit is the wall time where
  # the gap starts (02:00) or ends (03:00), found by bisecting the UTC
  # seconds between reading `naive` at the later offset (before the
  # change) and at the earlier one (after it).
  defp gap(naive) do
    before = naive |> NaiveDateTime.add(-3600) |> NaiveDateTime.to_erl()
    later = naive |> NaiveDateTime.add(3600) |> NaiveDateTime.to_erl()
    [utc_before | _] = :calendar.local_time_to_universal_time_dst(before)
    [utc_after | _] = :calendar.local_time_to_universal_time_dst(later)
    {period_before, period_after} = {period_at(utc_before), period_at(utc_after)}

    wall = naive |> NaiveDateTime.to_erl() |> :calendar.datetime_to_gregorian_seconds()

    change =
      bisect(
        wall - period_after.utc_offset,
        wall - period_before.utc_offset,
        period_after.utc_offset
      )

    {:gap, {period_before, wall_at(change + period_before.utc_offset)},
     {period_after, wall_at(change + period_after.utc_offset)}}
  end

  # The first UTC second in (lo, hi] whose offset is `offset`.
  defp bisect(lo, hi, _offset) when hi - lo <= 1, do: hi

  defp bisect(lo, hi, offset) do
    mid = div(lo + hi, 2)

    if period_at(:calendar.gregorian_seconds_to_datetime(mid)).utc_offset == offset,
      do: bisect(lo, mid, offset),
      else: bisect(mid, hi, offset)
  end

  defp wall_at(seconds),
    do: seconds |> :calendar.gregorian_seconds_to_datetime() |> NaiveDateTime.from_erl!()

  defp period_at(utc) do
    local = :calendar.universal_time_to_local_time(utc)

    offset =
      :calendar.datetime_to_gregorian_seconds(local) -
        :calendar.datetime_to_gregorian_seconds(utc)

    %{utc_offset: offset, std_offset: 0, zone_abbr: abbr(offset)}
  end

  defp abbr(offset) do
    sign = if offset < 0, do: "-", else: "+"
    hours = offset |> abs() |> div(3600)
    minutes = offset |> abs() |> rem(3600) |> div(60)
    sign <> String.pad_leading("#{hours}", 2, "0") <> if(minutes == 0, do: "", else: "#{minutes}")
  end
end
