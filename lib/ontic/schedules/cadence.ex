defmodule Ontic.Schedules.Cadence do
  @moduledoc """
  A routine's cadence (ontic.schedules.req.wall_clock): a five-field cron
  expression read on this Mac's wall clock, daylight saving time included.

  `Oban.Cron.Expression.next_at/2` moves the wall-clock fields of the
  DateTime it gets and keeps its UTC offset, so across a DST change it
  answers an hour off, and outside prod it raises for any zone but UTC.
  `next/3` does the math on the naive wall time instead: it shifts now
  into the zone through `Ontic.Ops.LocalZone`, asks Oban for the next
  wall time as if it were UTC, then reads that wall time back in the
  zone. A wall time the clocks skip runs at the first minute after the
  gap; one they repeat runs the first time.

  `preset/1` reads the expression back as the page's choice (daily,
  weekdays, weekly, hourly or custom) and `phrase/1` says it in words, so
  the expression stays the only record of the cadence. `check/2` refuses
  an expression that does not parse, `@reboot`, one whose day none of its
  months has, and any whose next 24 runs, read on a clock without daylight
  saving time, come less than 5 minutes apart.
  """
  alias Oban.Cron.Expression

  @unread "That schedule does not read as minute, hour, day, month and weekday."
  @never "That schedule never comes, since none of its months has that day. Pick another day or month."

  @floor_seconds 300
  @floor_runs 24
  @days ~w(Sundays Mondays Tuesdays Wednesdays Thursdays Fridays Saturdays)

  @type preset ::
          {:daily, 0..23, 0..59}
          | {:weekdays, 0..23, 0..59}
          | {:weekly, 0..6, 0..23, 0..59}
          | {:hourly, 0..59}
          | :custom

  @doc "The expression with its whitespace folded to single spaces."
  @spec normalize(String.t()) :: String.t()
  def normalize(cron) when is_binary(cron),
    do: cron |> String.split(~r/\s+/, trim: true) |> Enum.join(" ")

  @doc """
  Whether `cron` may drive a routine: five fields that parse, and no two
  of its next #{@floor_runs} runs less than 5 minutes apart. Answers an
  error in words.
  """
  @spec check(String.t(), DateTime.t(), keyword()) :: :ok | {:error, String.t()}
  def check(cron, now \\ DateTime.utc_now(), opts \\ []) do
    with {:ok, _expr} <- parse(cron),
         runs when is_list(runs) <- next_n(cron, @floor_runs, now, floor_opts(opts)) do
      runs
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.all?(fn [a, b] -> DateTime.diff(b, a) >= @floor_seconds end)
      |> if(
        do: :ok,
        else: {:error, "A routine runs at most once every 5 minutes. Pick a slower schedule."}
      )
    end
  end

  # The floor reads the expression on a clock without daylight saving
  # time, so an hourly routine is not refused the day before the spring
  # change, when its local runs crowd around the skipped hour.
  defp floor_opts(opts), do: Keyword.put(opts, :zone, "Etc/UTC")

  @doc """
  Parses five fields. `@reboot` and any other shortcut that never runs on a clock are
  refused, and so is a day that never comes, such as February 30. So `next/3` always
  finds a run.
  """
  @spec parse(String.t()) :: {:ok, Expression.t()} | {:error, String.t()}
  def parse(cron) when is_binary(cron) do
    with [_, _, _, _, _] = fields <- cron |> normalize() |> String.split(" "),
         {:error, _reason} <- parse_fields(fields) do
      {:error, if(never?(fields), do: @never, else: @unread)}
    else
      {:ok, expr} -> {:ok, expr}
      _other_count -> {:error, @unread}
    end
  end

  def parse(_cron), do: {:error, "Pick when the routine runs."}

  # Oban refuses a day that no month of the expression has. Without its months or
  # without its days the same expression parses.
  defp never?([minute, hour, day, month, weekday]) do
    match?({:ok, _}, parse_fields([minute, hour, day, "*", weekday])) and
      match?({:ok, _}, parse_fields([minute, hour, "*", month, weekday]))
  end

  defp parse_fields(fields) do
    fields |> Enum.join(" ") |> Expression.parse()
  rescue
    error -> {:error, error}
  end

  @doc """
  The first run of `cron` after `now`, in UTC, on the wall clock of
  `opts[:zone]` (default `Ontic.Ops.LocalZone.name/0`) read through
  `opts[:db]` (default `Ontic.Ops.LocalZone`).
  """
  @spec next(String.t() | Expression.t(), DateTime.t(), keyword()) ::
          DateTime.t() | {:error, String.t()}
  def next(cron, now, opts \\ [])

  def next(%Expression{} = expr, %DateTime{} = now, opts) do
    zone = Keyword.get_lazy(opts, :zone, &Ontic.Ops.LocalZone.name/0)
    db = Keyword.get(opts, :db, Ontic.Ops.LocalZone)
    now = DateTime.shift_zone!(now, "Etc/UTC", db)
    wall = now |> DateTime.shift_zone!(zone, db) |> DateTime.to_naive()
    after_wall(expr, wall, now, zone, db)
  end

  def next(cron, now, opts) when is_binary(cron) do
    with {:ok, expr} <- parse(cron), do: next(expr, now, opts)
  end

  # A repeated hour can read a wall time back as the first of two
  # instants, which may sit before now; step past it.
  defp after_wall(expr, wall, now, zone, db) do
    naive =
      expr
      |> Expression.next_at(DateTime.from_naive!(wall, "Etc/UTC"))
      |> DateTime.to_naive()

    at = naive |> in_zone(zone, db) |> DateTime.shift_zone!("Etc/UTC", db)

    if DateTime.compare(at, now) == :gt,
      do: at,
      else: after_wall(expr, naive, now, zone, db)
  end

  defp in_zone(naive, zone, db) do
    case DateTime.from_naive(naive, zone, db) do
      {:ok, at} -> at
      {:ambiguous, first, _second} -> first
      {:gap, _before, just_after} -> just_after
    end
  end

  @doc "The next `n` runs of `cron` after `now`, in UTC."
  @spec next_n(String.t(), pos_integer(), DateTime.t(), keyword()) ::
          [DateTime.t()] | {:error, String.t()}
  def next_n(cron, n, now, opts \\ []) do
    with {:ok, expr} <- parse(cron) do
      {runs, _last} =
        Enum.map_reduce(1..n, now, fn _i, from ->
          at = next(expr, from, opts)
          {at, at}
        end)

      runs
    end
  end

  ## Presets

  @doc "The expression for a preset."
  @spec cron(preset()) :: String.t()
  def cron({:daily, h, m}), do: "#{m} #{h} * * *"
  def cron({:weekdays, h, m}), do: "#{m} #{h} * * 1-5"
  def cron({:weekly, day, h, m}), do: "#{m} #{h} * * #{day}"
  def cron({:hourly, m}), do: "#{m} * * * *"

  @doc "Reads an expression back as the preset that would write it, else `:custom`."
  @spec preset(String.t()) :: preset()
  def preset(cron) when is_binary(cron) do
    case String.split(normalize(cron), " ") do
      [m, "*", "*", "*", "*"] -> with_minute(m)
      [m, h, "*", "*", "*"] -> with_clock(m, h, &{:daily, &1, &2})
      [m, h, "*", "*", "1-5"] -> with_clock(m, h, &{:weekdays, &1, &2})
      [m, h, "*", "*", day] -> with_day(m, h, day)
      _other -> :custom
    end
  end

  defp with_clock(m, h, build) do
    case {number(m, 0..59), number(h, 0..23)} do
      {m, h} when is_integer(m) and is_integer(h) -> build.(h, m)
      _other -> :custom
    end
  end

  defp with_minute(m) do
    case number(m, 0..59) do
      nil -> :custom
      m -> {:hourly, m}
    end
  end

  defp with_day(m, h, day) do
    case number(day, 0..7) do
      nil -> :custom
      day -> with_clock(m, h, &{:weekly, rem(day, 7), &1, &2})
    end
  end

  defp number(text, range) do
    case Integer.parse(text) do
      {n, ""} -> if n in range, do: n
      _other -> nil
    end
  end

  @doc """
  The cadence in words: "Daily at 09:00", "Weekdays at 08:30", "Fridays
  at 16:00", "Every hour at :15", else "Custom schedule".
  """
  @spec phrase(String.t()) :: String.t()
  def phrase(cron) when is_binary(cron) do
    case preset(cron) do
      {:daily, h, m} -> "Daily at " <> clock(h, m)
      {:weekdays, h, m} -> "Weekdays at " <> clock(h, m)
      {:weekly, day, h, m} -> Enum.at(@days, day) <> " at " <> clock(h, m)
      {:hourly, m} -> "Every hour at :" <> pad(m)
      :custom -> "Custom schedule"
    end
  end

  @doc "The plural weekday names, Sunday first, as the weekly pick lists them."
  @spec days() :: [String.t()]
  def days, do: @days

  @doc "A wall-clock time as HH:MM."
  @spec clock(0..23, 0..59) :: String.t()
  def clock(h, m), do: pad(h) <> ":" <> pad(m)

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(2, "0")
end
