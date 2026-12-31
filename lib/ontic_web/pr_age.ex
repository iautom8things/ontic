defmodule OnticWeb.PrAge do
  @moduledoc """
  How long ago a pull request reached the state that its row names
  (ontic.web.shell.req.pr_state_age). The workbench, /prs, a project's page and the title of a
  link take the words from here.

  The time belongs to the word on the row. A state whose time Ontic does not know has none, and
  the row shows no time then.
  """
  alias Ontic.Stamp

  @hour 60
  @day 24 * 60
  @week 7 * @day

  @type t :: %{word: String.t(), at: DateTime.t()}

  @doc """
  The word of `lamp` and since when it is so, from the `watches` of one pull request, or nil.
  Several can watch it, and the first that saw it end was the nearest to the time.
  """
  @spec of(%{code: atom(), words: String.t()}, [map()]) :: t() | nil
  def of(%{code: code, words: word}, watches) when code in [:merged, :closed] do
    seen = for %{status: ^code, state_changed_at: %DateTime{} = at} <- watches, do: at
    if seen != [], do: %{word: word, at: Enum.min(seen, DateTime)}
  end

  def of(_open, _watches), do: nil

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

  @doc ~s(In full: "Merged 6 minutes ago, 1:36 PM". After a week the exact time says it alone.)
  @spec full(t(), DateTime.t()) :: String.t()
  def full(%{word: word, at: at} = since, now) do
    case minutes(at, now) do
      n when n < 1 -> "#{word} just now, #{exact(since, now)}"
      n when n < @hour -> "#{word} #{count(n, "minute")} ago, #{exact(since, now)}"
      n when n < @day -> "#{word} #{count(div(n, @hour), "hour")} ago, #{exact(since, now)}"
      n when n < @week -> "#{word} #{count(div(n, @day), "day")} ago, #{exact(since, now)}"
      _older -> "#{word} #{exact(since, now)}"
    end
  end

  @doc "The clock today, else the day too."
  @spec exact(t(), DateTime.t()) :: String.t()
  def exact(%{at: at}, now),
    do: if(Stamp.same_day?(at, now), do: Stamp.clock(at), else: Stamp.exact(at))

  @doc "For a text that stands still, such as the title of a link: the word and the exact time."
  @spec still(t()) :: String.t()
  def still(%{word: word, at: at}), do: "#{word} #{Stamp.exact(at)}"

  defp minutes(at, now), do: now |> DateTime.diff(at) |> div(60)

  defp count(1, unit), do: "1 #{unit}"
  defp count(n, unit), do: "#{n} #{unit}s"
end
