defmodule OnticWeb.PrAge do
  @moduledoc """
  How long ago a pull request reached the state that its row names
  (ontic.web.shell.req.pr_state_age). The workbench, /prs, a project's page and the title of a
  link take the words from here.

  The time belongs to the word on the row. A state whose time Ontic does not know has none, and
  the row shows no time then.
  """
  alias Ontic.PrWatcher.Times
  alias Ontic.Stamp

  @hour 60
  @day 24 * 60
  @week 7 * @day

  # These happened once. Any other word holds for as long as it stands there.
  @events ~w(merged closed changes_requested)a

  @type t :: %{word: String.t(), at: DateTime.t(), lasts?: boolean()}

  @doc """
  The word of `lamp` and since when it is so, or nil. `snapshot` is the newest of the `watches` of
  one pull request.
  """
  @spec of(%{code: atom(), words: String.t()}, map(), [map()]) :: t() | nil
  def of(%{code: code, words: word}, snapshot, watches) do
    if at = at(code, snapshot, watches),
      do: %{word: word, at: at, lasts?: code not in @events}
  end

  # GitHub's own time. A watch from before Ontic asked for it has when Ontic saw the end, and of
  # several the first was the nearest to it.
  defp at(code, snapshot, watches) when code in [:merged, :closed] do
    case Enum.find_value([snapshot | watches], &told(&1, code)) do
      nil -> least(for %{status: ^code, state_changed_at: %DateTime{} = at} <- watches, do: at)
      at -> at
    end
  end

  defp at(code, snapshot, watches) do
    if Times.seen?(code) do
      found = for %{status: :active} = w <- watches, {:ok, at} <- [times(w, code)], do: at
      # Nil is from one that found it so already.
      if nil not in found, do: least(found)
    else
      told(snapshot, code)
    end
  end

  defp told(watch, code) do
    with {:ok, at} <- times(watch, code), do: at, else: (:error -> nil)
  end

  defp times(watch, code), do: Times.fetch(Map.get(watch, :details) || %{}, code)

  defp least([]), do: nil
  defp least(times), do: Enum.min(times, DateTime)

  @doc ~s(As a row has it: "6m", "3h", "2d", then the date, "Dec 9".)
  @spec short(t(), DateTime.t()) :: String.t()
  def short(%{at: at}, now) do
    case minutes(at, now) do
      n when n < 1 -> "now"
      n when n < @hour -> "#{n}m"
      n when n < @day -> "#{div(n, @hour)}h"
      n when n < @week -> "#{div(n, @day)}d"
      _older -> date(at, now)
    end
  end

  @doc "The day it happened, for a row that is a week old."
  @spec date(DateTime.t(), DateTime.t()) :: String.t()
  def date(at, now), do: at |> Stamp.local_date() |> Stamp.date(now)

  @doc """
  In full: "Merged 6 minutes ago, 1:36 PM", or "Blocked for 6 minutes, since 1:36 PM" for what
  still holds. After a week the exact time says it alone.
  """
  @spec full(t(), DateTime.t()) :: String.t()
  def full(%{word: word, at: at} = since, now) do
    long =
      case minutes(at, now) do
        n when n < 1 -> :now
        n when n < @hour -> count(n, "minute")
        n when n < @day -> count(div(n, @hour), "hour")
        n when n < @week -> count(div(n, @day), "day")
        _older -> nil
      end

    case {since.lasts?, long} do
      {true, none} when none in [nil, :now] -> "#{word} since #{exact(since, now)}"
      {true, long} -> "#{word} for #{long}, since #{exact(since, now)}"
      {false, nil} -> "#{word} #{exact(since, now)}"
      {false, :now} -> "#{word} just now, #{exact(since, now)}"
      {false, long} -> "#{word} #{long} ago, #{exact(since, now)}"
    end
  end

  @doc "The clock today, else the day too."
  @spec exact(t(), DateTime.t()) :: String.t()
  def exact(%{at: at}, now),
    do: if(Stamp.same_day?(at, now), do: Stamp.clock(at), else: Stamp.exact(at))

  @doc "For a text that stands still, such as the title of a link: the word and the exact time."
  @spec still(t()) :: String.t()
  def still(%{word: word, at: at, lasts?: lasts?}),
    do: "#{word} #{if lasts?, do: "since "}#{Stamp.exact(at)}"

  defp minutes(at, now), do: now |> DateTime.diff(at) |> div(60)

  defp count(1, unit), do: "1 #{unit}"
  defp count(n, unit), do: "#{n} #{unit}s"
end
