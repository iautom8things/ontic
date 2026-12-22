defmodule Ontic.Usage.Pace do
  @moduledoc """
  The one pace rule for a quota window (ontic.web.shell.req.usage_pace):
  /usage, the composer's quota line and Instances read a window's level,
  meter tone and words here, so they never disagree.

  A window is used up when agent-usage reports it blocked or at 100
  percent, near its limit at 80 percent or more, and ahead of pace when
  at least 20 percent is used and that runs at least 15 points past the
  share of the window that has gone. A ratio such as "2x pace" jumps
  early in a window (7 percent used at 3 percent gone reads 2.3x), so the
  rule takes points.

  Every function takes the window map `Ontic.Usage.windows/1` gives and
  reads nothing else.
  """

  @near 80
  @exhausted 95
  @ahead_floor 20
  @ahead_points 15

  @type level :: :used_up | :near | :ahead | nil

  @doc """
  Whether a quota window is genuinely exhausted (`:blocked` or >= #{@exhausted}%
  used) and should hold repeating watches. Soft pace levels (`:ahead`, `:near`)
  must never freeze repeating watches.
  """
  @spec exhausted?(map()) :: boolean()
  def exhausted?(%{state: :blocked}), do: true
  def exhausted?(%{used: used}) when is_number(used) and used >= @exhausted, do: true
  def exhausted?(_window), do: false

  @doc """
  The window's level: `:used_up`, `:near`, `:ahead` or nil when it has
  room. The first that holds wins, in that order.
  """
  @spec level(map()) :: level()
  def level(%{state: :blocked}), do: :used_up
  def level(%{used: used}) when is_number(used) and used >= 100, do: :used_up
  def level(%{used: used}) when is_number(used) and used >= @near, do: :near
  def level(window), do: if(ahead?(window), do: :ahead)

  @doc "Whether the window is clearly past the share of it that has gone."
  @spec ahead?(map()) :: boolean()
  def ahead?(%{state: :ok, used: used, elapsed: elapsed})
      when is_number(used) and is_number(elapsed),
      do: used >= @ahead_floor and used - elapsed >= @ahead_points

  def ahead?(_window), do: false

  @doc """
  The meter's fill: `:stuck` used up, `:ink` near its limit or ahead of
  pace, `:quiet` with room. Near and ahead take ink and words, never a
  warning color.
  """
  @spec tone(map()) :: :stuck | :ink | :quiet
  def tone(window) do
    case level(window) do
      :used_up -> :stuck
      nil -> :quiet
      _near_or_ahead -> :ink
    end
  end

  @doc "The word that goes with an ink or stuck meter, nil with room."
  @spec status_words(map()) :: String.t() | nil
  def status_words(window), do: level_words(level(window))

  @doc "A level in words: Used up, Near limit, Ahead of pace, or nil."
  @spec level_words(level()) :: String.t() | nil
  def level_words(:used_up), do: "Used up"
  def level_words(:near), do: "Near limit"
  def level_words(:ahead), do: "Ahead of pace"
  def level_words(nil), do: nil

  @doc """
  Orders windows closest to a limit first: used up, near its limit, ahead
  of pace, then the rest, each group by percent used, most first.
  """
  @spec closest_first([map()]) :: [map()]
  def closest_first(windows), do: Enum.sort_by(windows, &rank/1)

  @doc """
  The windows that qualify for the "Closest to a limit" strip, at most
  `n`: only those with a level, closest first.
  """
  @spec closest([map()], pos_integer()) :: [map()]
  def closest(windows, n \\ 3) do
    windows
    |> Enum.filter(&level/1)
    |> closest_first()
    |> Enum.take(n)
  end

  @doc """
  The level of `windows` that is furthest along, for a profile's head:
  the first window's level after `closest_first/1`.
  """
  @spec worst([map()]) :: level()
  def worst(windows) do
    case closest_first(windows) do
      [first | _rest] -> level(first)
      [] -> nil
    end
  end

  @doc """
  Whether a thread's composer warns about this window: near its limit or
  used up on either default window, or ahead of pace on the 7d window.
  A 5h window ahead of pace is common and passes quickly, so it never
  warns.
  """
  @spec warns?(map()) :: boolean()
  def warns?(window) do
    case level(window) do
      level when level in [:used_up, :near] -> true
      :ahead -> window.window == "7d"
      nil -> false
    end
  end

  defp rank(window) do
    order =
      case level(window) do
        :used_up -> 0
        :near -> 1
        :ahead -> 2
        nil -> 3
      end

    {order, -(number(window[:used]) || 0)}
  end

  defp number(n) when is_number(n), do: n
  defp number(_other), do: nil
end
