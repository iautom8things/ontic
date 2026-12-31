defmodule OnticWeb.Wakes do
  @moduledoc """
  What will wake an agent, in words (ontic.web.shell.req.icon_meanings): `line/2` says when, and
  `counts/1` by what. Both take a guard of `OnticWeb.ThreadGuard` or of a sidebar row. A row of a
  linked machine knows only how many there are (`count`).
  """
  alias Ontic.Stamp

  @doc """
  "Wakes at 1:35 PM", "Wakes when the PR changes" where no time is known, or nil when nothing
  will. A time that has come reads "Wakes soon", since a limit can hold a run back.
  """
  @spec line(map() | nil, DateTime.t()) :: String.t() | nil
  def line(guard, now \\ DateTime.utc_now())
  def line(nil, _now), do: nil

  def line(guard, now) do
    at = guard[:next_run_at]

    cond do
      total(guard) == 0 ->
        nil

      at && DateTime.after?(at, now) ->
        "Wakes " <> Stamp.at(at, now)

      at ->
        "Wakes soon"

      n(guard, :pr_watches) == 1 ->
        "Wakes when the PR changes"

      n(guard, :pr_watches) > 1 ->
        "Wakes when one of its PRs changes"

      paused?(guard) ->
        if(n(guard, :paused_watches) == 1, do: "Timer paused", else: "Timers paused")

      true ->
        "Wakes by itself"
    end
  end

  @doc "What wakes it, such as \"1 timer, 2 routines, 1 pull request\", or nil."
  @spec counts(map() | nil) :: String.t() | nil
  def counts(nil), do: nil
  def counts(%{count: 1}), do: "1 timer, routine or pull request"
  def counts(%{count: n}) when n > 1, do: "#{n} timers, routines or pull requests"

  def counts(guard) do
    [
      {timers(guard), "timer"},
      {n(guard, :routines), "routine"},
      {n(guard, :pr_watches), "pull request"}
    ]
    |> Enum.filter(fn {n, _word} -> n > 0 end)
    |> Enum.map_join(", ", fn {n, word} -> "#{n} #{word}#{if n > 1, do: "s"}" end)
    |> then(&if(&1 != "", do: &1))
  end

  @doc "Both, as the tooltip has them."
  @spec title(map() | nil, DateTime.t()) :: String.t() | nil
  def title(guard, now \\ DateTime.utc_now()) do
    if line = line(guard, now), do: Enum.join([line, counts(guard)], " · ")
  end

  defp total(%{count: n}), do: n
  defp total(guard), do: timers(guard) + n(guard, :routines) + n(guard, :pr_watches)

  defp timers(guard),
    do: n(guard, :active_watches) + n(guard, :held_watches) + n(guard, :paused_watches)

  defp paused?(guard),
    do: n(guard, :paused_watches) > 0 and n(guard, :paused_watches) == total(guard)

  defp n(guard, key), do: guard[key] || 0
end
