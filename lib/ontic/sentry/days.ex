defmodule Ontic.Sentry.Days do
  @moduledoc """
  What a watch counted on each day, in UTC, for 30 days (ontic.sentry.days). It holds numbers
  alone. The issues below the floor are counted once a day each, so the running day keeps their
  Sentry numbers. The next day only their count is left.
  """

  alias Ontic.Events.Source

  @keep 30
  @most 1_000
  @told 3

  @typedoc "The counts of each day by its date, as they are saved."
  @type t :: %{String.t() => %{String.t() => non_neg_integer() | [String.t()]}}

  @doc "`days` with `counts` added to the day of `at`."
  @spec add(t(), DateTime.t(), %{String.t() => non_neg_integer()}) :: t()
  def add(days, at, counts), do: on(days, at, &Map.merge(&1, counts, fn _key, a, b -> a + b end))

  @doc """
  Notes the issues `small` as below the floor on the day of `at`, and those of `opened` as no longer.
  """
  @spec small(t(), DateTime.t(), [String.t()], [String.t()]) :: t()
  def small(days, at, small, opened) do
    on(days, at, fn day ->
      ids = Enum.filter(small, &(&1 =~ ~r/\A\d{1,20}\z/))

      Map.put(
        day,
        "small",
        ((day["small"] || []) ++ ids) |> Enum.uniq() |> Kernel.--(opened) |> Enum.take(@most)
      )
    end)
  end

  defp on(days, at, change) do
    today = at |> DateTime.to_date() |> Date.to_iso8601()

    days
    |> Map.new(fn
      {^today, day} -> {today, day}
      {date, day} -> {date, over(day)}
    end)
    |> Map.put(today, change.(days[today] || %{}))
    |> Enum.sort(:desc)
    |> Enum.take(@keep)
    |> Map.new()
  end

  defp over(%{"small" => ids} = day) when is_list(ids), do: %{day | "small" => length(ids)}
  defp over(day), do: day

  @doc """
  One sentence with what a watch did a day, over its last three days or since it began at `since`.
  The requests are those of the login `source`, which may serve several watches.
  """
  @spec words(t(), Source.t(), DateTime.t(), DateTime.t()) :: String.t()
  def words(days, source, since, at) do
    midnight = at |> DateTime.to_date() |> Date.add(-@told) |> DateTime.new!(~T[00:00:00])
    since = Enum.max([since, midnight], DateTime)
    asked = "#{a_day(days, "questions", since, at)} questions"
    filed = "#{a_day(days, "tickets", since, at)} tickets"
    small = "#{a_day(days, "small", since, at)} issues below the floor"

    if source.machine == "" do
      requests = a_day(source.days, "requests", since, at)
      "A day: #{asked}, #{filed}, #{small} and #{requests} requests to Sentry with this login."
    else
      "A day: #{asked}, #{filed} and #{small}. #{source.machine} counts the requests to Sentry."
    end
  end

  @doc "How many of `key` there were a day, from `since` to `at`, to one decimal."
  @spec a_day(t(), String.t(), DateTime.t(), DateTime.t()) :: float()
  def a_day(days, key, since, at) do
    first = since |> DateTime.to_date() |> Date.to_iso8601()
    total = for({date, day} <- days, date >= first, do: number(day[key])) |> Enum.sum()
    Float.round(total / max(DateTime.diff(at, since) / 86_400, 1), 1)
  end

  defp number(nil), do: 0
  defp number(ids) when is_list(ids), do: length(ids)
  defp number(n), do: n
end
