defmodule Ontic.Icons do
  @moduledoc """
  The icon of each meaning that a clock, a bell or a pin could have
  (ontic.web.shell.req.icon_meanings). One meaning has one icon, and no other place names these
  icons: `mix ontic.lint.controls` refuses that.

    * `:wakes` - something will wake this agent: a timer, a routine, a pull request it watches
    * `:snooze` - Snooze, and what is snoozed
    * `:wake_now` - ends a snooze at once
    * `:queued` - it waits its turn or is pending: a queued message, checks that run
    * `:time` - a time, a history, or the choice of a time
    * `:pin` and `:unpin` - Pin and what is pinned, and Unpin
  """

  @type meaning :: :wakes | :snooze | :wake_now | :queued | :time | :pin | :unpin
  @type size :: :micro | :mini | :outline

  # Whole names, since Tailwind finds a class only where it is written out.
  @icons %{
    wakes: %{micro: "hero-alarm-clock-micro", mini: "hero-alarm-clock-mini"},
    snooze: %{micro: "hero-bell-snooze-micro", mini: "hero-bell-snooze-mini"},
    wake_now: %{micro: "hero-bell-alert-micro", mini: "hero-bell-alert-mini"},
    queued: %{micro: "hero-hourglass-micro", mini: "hero-hourglass-mini"},
    time: %{micro: "hero-clock-micro", mini: "hero-clock-mini", outline: "hero-clock"},
    pin: %{micro: "hero-pin-micro", mini: "hero-pin-mini"},
    unpin: %{micro: "hero-pin-slash-micro", mini: "hero-pin-slash-mini"}
  }

  @doc "The name of the icon for `meaning`, as `<.icon>` takes it."
  @spec of(meaning(), size()) :: String.t()
  def of(meaning, size \\ :micro), do: @icons |> Map.fetch!(meaning) |> Map.fetch!(size)
end
