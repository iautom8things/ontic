defmodule Ontic.Runtime.Session.Schedule do
  @moduledoc """
  A program's own timers and loops as the session keeps them
  (ontic.runtime.session.req.own_schedules). The program says when one is
  set and when it is next due, and never that it rang: it only starts a
  turn by itself. A schedule that was due by then is the one that rang.
  """
  alias Ontic.Schedules.Cadence

  @doc "Whether a job is a timer or a loop, which waits, rather than work that runs."
  @spec schedule?(map()) :: boolean()
  def schedule?(%{shows: shows}) when shows in [:timer, :loop], do: true
  def schedule?(_job), do: false

  @doc "A job as it starts, with its first time when its rule gives one and the program did not."
  @spec set(map(), DateTime.t()) :: map()
  def set(%{in_seconds: seconds} = job, now),
    do: job |> Map.delete(:in_seconds) |> Map.put(:next_at, DateTime.add(now, round(seconds)))

  def set(%{cron: cron} = job, now) when not is_map_key(job, :next_at),
    do: Map.put(job, :next_at, next(cron, now))

  def set(job, _now), do: job

  @doc "Whether `job` was due at `now`."
  @spec due?(map(), DateTime.t()) :: boolean()
  def due?(%{next_at: %DateTime{} = at}, now), do: DateTime.compare(at, now) != :gt
  def due?(_job, _now), do: false

  @doc "A loop after a round that began at `now`, with its next time when its rule gives one."
  @spec rang(map(), DateTime.t()) :: map()
  def rang(job, now) do
    job
    |> Map.merge(%{rounds: Map.get(job, :rounds, 0) + 1, last_at: now})
    |> Map.put(:next_at, next(job[:cron], now))
  end

  # Claude reads a cron rule on the machine's own clock.
  defp next(cron, now) when is_binary(cron) do
    case Cadence.next(cron, now) do
      %DateTime{} = at -> at
      {:error, _reason} -> nil
    end
  end

  defp next(_cron, _now), do: nil
end
