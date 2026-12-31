defmodule Ontic.Stamp do
  @moduledoc """
  The one way a time reads in Ontic (docs/design/STYLE.md, Copy;
  ontic.web.shell.req.stamps), on 12 hours with AM and PM unless they picked 24: the clock alone for a time on the day it is
  read against, which is today unless the caller names a day its page
  already shows, the weekday within six days either side, then the date.
  Every time a page, a toast or an item's words show goes through
  `stamp/2`, `at/2` or `range/3` on the display clock
  (the host clock outside connected views), so nothing days old reads as a bare "9:13 AM".
  The controls lint's clock_only rule refuses a clock-only strftime
  anywhere in lib/ontic_web.
  """

  alias Ontic.Ops.LocalZone

  # No line breaks between the time and its AM or PM.
  @twelve "%-I:%M\u00A0%p"

  @host %{choice: nil, zone: nil, twelve?: true}

  # Each LiveView owns its display clock. Jobs keep the host clock.
  def configure(params) do
    choice = zone(params["zone"])
    current = choice || zone(params["browser_zone"])
    Process.put(__MODULE__, %{choice: choice, zone: current, twelve?: params["clock"] != "24"})
  end

  @doc """
  The display clock of this process. A task takes the one of the process that started it, so what
  a page reads beside itself has the times of the page.
  """
  @spec preferences() :: %{choice: String.t() | nil, zone: String.t() | nil, twelve?: boolean()}
  def preferences do
    with nil <- Process.get(__MODULE__) do
      preferences = Enum.find_value(Process.get(:"$callers", []), @host, &of/1)
      Process.put(__MODULE__, preferences)
      preferences
    end
  end

  defp of(pid) do
    case :erlang.process_info(pid, {:dictionary, __MODULE__}) do
      {_key, %{} = preferences} -> preferences
      _none_or_gone -> nil
    end
  end

  @zone_header "x-ontic-zone"
  @clock_header "x-ontic-clock"

  @doc "The names of the headers that `headers/0` gives."
  @spec header_names() :: [String.t()]
  def header_names, do: [@zone_header, @clock_header]

  @doc """
  The headers that tell a linked machine the reader's clock, for the sentences with a time that it
  answers. None without a reader, as from a job, and then that machine keeps its own clock.
  """
  @spec headers() :: [{String.t(), String.t()}]
  def headers do
    case preferences() do
      %{zone: nil, twelve?: true} -> []
      %{zone: nil} -> [{@clock_header, "24"}]
      %{zone: zone, twelve?: true} -> [{@zone_header, zone}, {@clock_header, "12"}]
      %{zone: zone} -> [{@zone_header, zone}, {@clock_header, "24"}]
    end
  end

  @doc """
  Takes the reader's clock from the `headers` of a request, or this machine's when they name none:
  the process of a connection answers one request after another.
  """
  @spec from_headers([{String.t(), String.t()}]) :: :ok
  def from_headers(headers) do
    headers = Map.new(headers)
    configure(%{"zone" => headers[@zone_header], "clock" => headers[@clock_header]})
    :ok
  end

  def zone(name) when is_binary(name) and byte_size(name) in 1..100 do
    if match?({:ok, _}, DateTime.shift_zone(DateTime.utc_now(), name, Tz.TimeZoneDatabase)),
      do: name
  end

  def zone(_), do: nil

  @doc """
  Whether clocks in two zones read the same through the coming year. Two zones can agree
  today and differ after a clock change, and one zone can have two names ("UTC", "Etc/UTC").
  """
  @spec same_clock?(String.t(), String.t(), DateTime.t()) :: boolean()
  def same_clock?(a, b, now \\ DateTime.utc_now())
  def same_clock?(zone, zone, _now), do: true

  def same_clock?(a, b, now) do
    Enum.all?(0..52, fn week ->
      at = DateTime.add(now, week * 7, :day)
      wall_at(at, a) == wall_at(at, b)
    end)
  end

  # The host's zone can be one that the zone data does not know ("localtime").
  defp wall_at(at, name) do
    database = if zone(name), do: Tz.TimeZoneDatabase, else: LocalZone
    at |> DateTime.shift_zone!(name, database) |> DateTime.to_naive()
  end

  def wall(<<hour::binary-size(2), ":", minute::binary-size(2)>> = value) do
    with true <- preferences().twelve?,
         {:ok, time} <- Time.from_iso8601(hour <> ":" <> minute <> ":00") do
      Calendar.strftime(time, @twelve)
    else
      _ -> value
    end
  end

  def wall(value), do: value

  defp format(pattern) do
    if preferences().twelve?, do: String.replace(pattern, "%H:%M", @twelve), else: pattern
  end

  @type time :: DateTime.t() | NaiveDateTime.t() | nil

  @doc "Time left until reset, with the nearest minute on the reader's clock."
  @spec deadline(time(), DateTime.t()) :: String.t()
  def deadline(nil, _now), do: ""

  def deadline(at, now) do
    seconds = DateTime.diff(utc(at), now)

    if seconds <= 0 do
      "now"
    else
      reset = at |> utc() |> DateTime.add(30) |> local()

      prefix =
        case days(reset, now) do
          0 -> ""
          n when n < 7 -> String.slice(Calendar.strftime(reset, "%a"), 0, 2) <> " "
          _ -> Calendar.strftime(reset, "%b %-d, ")
        end

      format =
        cond do
          not preferences().twelve? -> "%H:%M"
          reset.minute == 0 -> "%-I%p"
          true -> "%-I:%M%p"
        end

      "#{remaining(seconds)} (#{prefix}#{Calendar.strftime(reset, format)})"
    end
  end

  defp remaining(seconds) when seconds < 60, do: "<1m"
  defp remaining(seconds) when seconds < 3600, do: "#{div(seconds, 60)}m"

  defp remaining(seconds) when seconds < 86400,
    do: "#{div(seconds, 3600)}h" <> remainder_unit(rem(div(seconds, 60), 60), "m")

  defp remaining(seconds),
    do: "#{div(seconds, 86400)}d" <> remainder_unit(rem(div(seconds, 3600), 24), "h")

  defp remainder_unit(0, _unit), do: ""
  defp remainder_unit(n, unit), do: " #{n}#{unit}"

  @doc ~S"""
  A time as a label: "6:41 AM" on `ref`'s day (today by default), "Thu 6:41 AM"
  within six days either side, "Nov 28, 6:41 AM" in the same year, else
  "Nov 28 2025, 6:41 AM". `ref` may be a day the page already shows, such
  as the start of the session whose turns these are. Nil reads "".
  """
  @spec stamp(time(), DateTime.t()) :: String.t()
  def stamp(at, ref \\ DateTime.utc_now())
  def stamp(nil, _ref), do: ""

  def stamp(at, ref) do
    local = local(at)

    format =
      case days(local, ref) do
        0 -> "%H:%M"
        d when abs(d) <= 6 -> "%a %H:%M"
        _ -> if same_year?(local, ref), do: "%b %-d, %H:%M", else: "%b %-d %Y, %H:%M"
      end

    Calendar.strftime(local, format(format))
  end

  @doc ~S"""
  A time inside a sentence, after a verb: "at 6:41 AM" today, "yesterday at
  6:41 AM", "tomorrow at 4:00 AM", "on Thu at 6:41 AM" within six days either
  side, "on Nov 28 at 6:41 AM" in the same year, else "on Nov 28 2025 at
  6:41 AM". "Asked #{Stamp.at(hold.inserted_at)}." Nil reads "".
  """
  @spec at(time(), DateTime.t()) :: String.t()
  def at(at, now \\ DateTime.utc_now())
  def at(nil, _now), do: ""

  def at(at, now) do
    local = local(at)
    clock = Calendar.strftime(local, format("%H:%M"))

    case days(local, now) do
      0 -> "at " <> clock
      -1 -> "yesterday at " <> clock
      1 -> "tomorrow at " <> clock
      d when abs(d) <= 6 -> Calendar.strftime(local, "on %a at ") <> clock
      _ -> Calendar.strftime(local, on_date(local, now)) <> clock
    end
  end

  @doc ~S"""
  A span: "Thu 6:41 to 7:58 AM" when it ends on the day it started, both
  in the morning or both after noon, "Thu 6:41 AM to 1:05 PM" when not, else
  "Thu 11:10 PM to Fri 1:05 AM". The start reads against `now`, the end
  against the start.
  """
  @spec range(time(), time(), DateTime.t()) :: String.t()
  def range(from, to, now \\ DateTime.utc_now())
  def range(from, nil, now), do: stamp(from, now)

  def range(from, to, now) do
    start = stamp(from, now)

    start =
      if same_day?(from, to) and half(from) == half(to),
        do: String.replace(start, ~r/\x{A0}[AP]M$/u, ""),
        else: start

    start <> " to " <> stamp(to, utc(from))
  end

  defp half(at), do: div(local(at).hour, 12)

  @doc ~S"""
  The clock alone, "6:41 AM", for a time beside one that already names its day,
  such as when a message was read. Anything else reads `stamp/2`.
  """
  @spec clock(time()) :: String.t()
  def clock(nil), do: ""
  def clock(at), do: at |> local() |> Calendar.strftime(format("%H:%M"))

  @doc ~S"""
  A time as people say it, for things that were made: "just now", "20 minutes ago",
  "4 hours ago" today, "Yesterday at 4 PM", "Sunday at 4 PM" within six days, to the half
  hour, then "Dec 9", with its year when that is another one. The page keeps `exact/1`
  within reach. Nil reads "".
  """
  @spec ago(time(), DateTime.t()) :: String.t()
  def ago(at, now \\ DateTime.utc_now())
  def ago(nil, _now), do: ""

  def ago(at, now) do
    local = local(at)
    minutes = now |> DateTime.diff(utc(at)) |> div(60)

    case days(local, now) do
      _any when minutes in 0..59 -> minutes_ago(minutes)
      0 when minutes > 0 -> count_ago(div(minutes, 60), "hour")
      -1 -> "Yesterday at " <> half_hour(local)
      d when d in -6..-2//1 -> Calendar.strftime(local, "%A at ") <> half_hour(local)
      d when d < 0 -> local |> DateTime.to_date() |> date(now)
      # A clock that runs ahead, or a time still to come.
      _ahead -> if minutes > -5, do: "just now", else: stamp(at, now)
    end
  end

  defp minutes_ago(0), do: "just now"
  defp minutes_ago(n), do: count_ago(n, "minute")

  defp count_ago(1, unit), do: "1 #{unit} ago"
  defp count_ago(n, unit), do: "#{n} #{unit}s ago"

  # Rounded within its day, so a late evening never reads as the next morning.
  defp half_hour(local) do
    half = min(round((local.hour * 60 + local.minute) / 30), 47)
    time = Time.new!(div(half, 2), rem(half, 2) * 30, 0)

    pattern =
      if preferences().twelve? and time.minute == 0, do: "%-I\u00A0%p", else: format("%H:%M")

    Calendar.strftime(time, pattern)
  end

  @doc ~S"""
  A time in full, "Sun, Dec 28 2026, 16:12", beside one that `ago/2` rounds. Nil reads "".
  """
  @spec exact(time()) :: String.t()
  def exact(nil), do: ""
  def exact(at), do: at |> local() |> Calendar.strftime(format("%a, %b %-d %Y, %H:%M"))

  @doc ~S"""
  A calendar date on its own: "Dec 15", or "Dec 15 2025" outside the
  reference year. A date-only field keeps the day it names in every zone.
  """
  @spec date(Date.t() | String.t() | nil, DateTime.t() | Date.t()) :: String.t()
  def date(value, ref \\ DateTime.utc_now())
  def date(nil, _ref), do: ""

  def date(value, ref) when is_binary(value) do
    case Date.from_iso8601(value) do
      {:ok, day} -> date(day, ref)
      {:error, _} -> ""
    end
  end

  def date(%Date{} = day, %Date{} = ref) do
    Calendar.strftime(day, if(day.year == ref.year, do: "%b %-d", else: "%b %-d %Y"))
  end

  def date(%Date{} = day, ref), do: date(day, ref |> local() |> DateTime.to_date())

  @doc "Today's date on the display clock, for comparing a date-only field such as a deferral."
  @spec today() :: Date.t()
  def today, do: DateTime.utc_now() |> local() |> DateTime.to_date()

  @doc "The day a time falls on, on the display clock."
  @spec local_date(DateTime.t()) :: Date.t()
  def local_date(at), do: at |> local() |> DateTime.to_date()

  @doc "Parses the offset-free UTC minute printed by bw history."
  @spec parse_local(String.t()) :: {:ok, DateTime.t()} | {:error, atom()}
  def parse_local(<<date::binary-size(10), " ", clock::binary-size(5)>>) do
    with {:ok, minute} <- NaiveDateTime.from_iso8601(date <> "T" <> clock <> ":00") do
      DateTime.from_naive(minute, "Etc/UTC")
    end
  end

  def parse_local(_value), do: {:error, :invalid_format}

  @doc """
  The day a list files a time under, read against `ref` on the display
  clock: `:today` (and anything still ahead), `:yesterday` or `:earlier`.
  """
  @spec day(time(), DateTime.t()) :: :today | :yesterday | :earlier
  def day(at, ref \\ DateTime.utc_now()) do
    case days(local(at), ref) do
      d when d >= 0 -> :today
      -1 -> :yesterday
      _ -> :earlier
    end
  end

  @doc "Whether two times fall on the same day on the display clock."
  @spec same_day?(time(), time()) :: boolean()
  def same_day?(a, b), do: days(local(a), b) == 0

  defp on_date(local, now),
    do: if(same_year?(local, now), do: "on %b %-d at ", else: "on %b %-d %Y at ")

  # Calendar days from ref's local day to at's: -1 is the day before.
  defp days(local, ref), do: Date.diff(DateTime.to_date(local), DateTime.to_date(local(ref)))

  defp same_year?(local, ref), do: local.year == local(ref).year

  @doc "An instant in the display zone, for calendar headings and dividers."
  def local(at) do
    at = utc(at)

    {name, db} =
      case preferences().zone do
        nil -> {LocalZone.name(), LocalZone}
        name -> {name, Tz.TimeZoneDatabase}
      end

    case DateTime.shift_zone(at, name, db) do
      {:ok, local} -> local
      {:error, _reason} -> at
    end
  end

  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")
  defp utc(%DateTime{} = at), do: at
end
