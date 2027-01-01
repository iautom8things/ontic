defmodule Ontic.Terminals.Backend.Tmux.Screen do
  @moduledoc """
  Makes a seed of what tmux keeps of a screen: the lines with their colors, where the cursor
  stands and which modes are on.

  tmux has no word for the color the program writes with at that moment, so text that goes on
  in the middle of a colored line starts in the default color.
  """

  alias Ontic.Terminals.Backend.Tmux.Stream

  @formats ~w(window_width window_height history_size cursor_x cursor_y alternate_on
              alternate_saved_x alternate_saved_y scroll_region_upper scroll_region_lower
              cursor_flag insert_flag keypad_cursor_flag keypad_flag wrap_flag origin_flag
              mouse_standard_flag mouse_button_flag mouse_all_flag mouse_utf8_flag mouse_sgr_flag
              bracket_paste_flag)

  # Older versions leave a flag they do not know empty.
  @modes [
    {"insert_flag", "1", "\e[4h"},
    {"keypad_cursor_flag", "1", "\e[?1h"},
    {"keypad_flag", "1", "\e="},
    {"wrap_flag", "0", "\e[?7l"},
    {"mouse_standard_flag", "1", "\e[?1000h"},
    {"mouse_button_flag", "1", "\e[?1002h"},
    {"mouse_all_flag", "1", "\e[?1003h"},
    {"mouse_utf8_flag", "1", "\e[?1005h"},
    {"mouse_sgr_flag", "1", "\e[?1006h"},
    {"bracket_paste_flag", "1", "\e[?2004h"},
    {"cursor_flag", "0", "\e[?25l"}
  ]

  @doc "The tmux commands that answer what `seed/2` needs, one answer each."
  @spec commands(String.t()) :: [String.t()]
  def commands(pane) do
    [
      "display-message -p -t #{pane} '#{Enum.map_join(@formats, "|", &"\#{#{&1}}")}'",
      # What was scrolled out, with wrapped lines whole, so it wraps anew at another width.
      "capture-pane -p -e -J -t #{pane} -S - -E -1",
      "capture-pane -p -e -N -t #{pane} -S 0",
      # The screen below a full-screen program.
      "capture-pane -p -e -N -a -q -t #{pane}",
      # The start of an escape sequence whose end has not come yet.
      "capture-pane -p -P -C -t #{pane}"
    ]
  end

  @doc "The seed from the answers, with the newest of the scrollback that fits in `max_bytes`."
  @spec seed([[binary()]], pos_integer()) ::
          {:ok, %{vt: binary(), size: Ontic.Terminals.Backend.size()}}
          | {:error, :gone}
  def seed([[state], history, visible, below, pending], max_bytes) do
    state = @formats |> Enum.zip(String.split(state, "|")) |> Map.new()
    number = fn name -> String.to_integer(state[name]) end

    if state["window_width"] in [nil, ""] do
      {:error, :gone}
    else
      rows = number.("window_height")
      # With nothing scrolled out, tmux answers the first line of the screen.
      history = if number.("history_size") == 0, do: [], else: history

      {first, second} =
        if state["alternate_on"] == "1" do
          back = at(number.("alternate_saved_x"), number.("alternate_saved_y"))

          {paint(below, rows),
           [back, "\e[?1049h\e[H", Enum.intersperse(paint(visible, rows), "\r\n")]}
        else
          {paint(visible, rows), []}
        end

      ending = [
        second,
        modes(state),
        cursor(state, number),
        Enum.map(pending, &Stream.unescape/1)
      ]

      room = max_bytes - IO.iodata_length([first, ending]) - 2 * rows
      lines = newest(paint(history), room) ++ first

      # Line drawing characters come as letters between ^N and ^O.
      vt = ["\e)0", Enum.intersperse(lines, "\r\n"), ending]
      {:ok, %{vt: IO.iodata_to_binary(vt), size: {number.("window_width"), rows}}}
    end
  end

  def seed(_other, _max_bytes), do: {:error, :gone}

  defp modes(state), do: for({flag, on, mode} <- @modes, state[flag] == on, do: mode)

  defp cursor(state, number) do
    {upper, lower} = {number.("scroll_region_upper"), number.("scroll_region_lower")}
    {x, y} = {number.("cursor_x"), number.("cursor_y")}

    region =
      if {upper, lower + 1} != {0, number.("window_height")}, do: "\e[#{upper + 1};#{lower + 1}r"

    # With the origin mode on, rows count from the top of the scroll region.
    {origin, y} = if state["origin_flag"] == "1", do: {"\e[?6h", max(y - upper, 0)}, else: {[], y}
    [region || [], origin, at(x, y)]
  end

  defp at(x, y), do: "\e[#{y + 1};#{x + 1}H"

  defp newest(lines, room) do
    lines
    |> Enum.reverse()
    |> Enum.reduce_while({[], room}, fn line, {kept, room} ->
      room = room - IO.iodata_length(line) - 2
      if room < 0, do: {:halt, {kept, room}}, else: {:cont, {[line | kept], room}}
    end)
    |> elem(0)
  end

  ## Lines

  defp paint(lines, rows), do: lines |> Enum.take(rows) |> paint() |> pad(rows)
  defp pad(lines, rows), do: lines ++ List.duplicate("", rows - length(lines))

  # tmux goes on with the colors of one line in the next. Each line has to start with them by
  # itself and end without: the first lines may be left out, and a terminal that scrolls fills
  # the new line with the background of the moment.
  defp paint(lines) do
    {lines, _pen} =
      Enum.map_reduce(lines, %{}, fn line, pen ->
        next = pen(line, pen)
        # Spaces up to the edge without a color are only what tmux filled the line with.
        line = if next == %{}, do: String.trim_trailing(line, " "), else: line
        ending = if pen == %{} and next == %{}, do: [], else: "\e[m\x0f"
        {[Map.values(pen), line, ending], next}
      end)

    lines
  end

  defp pen(line, pen) do
    ~r/\e\[([\d;:]*)m|[\x0e\x0f]/
    |> Regex.scan(line)
    |> Enum.reduce(pen, fn
      ["\x0e"], pen -> Map.put(pen, :letters, "\x0e")
      ["\x0f"], pen -> Map.delete(pen, :letters)
      [sgr, codes], pen -> sgr(codes, sgr, pen)
    end)
  end

  defp sgr(codes, sgr, pen) do
    case codes |> String.split([";", ":"], parts: 2) |> hd() |> Integer.parse() do
      reset when reset in [:error, {0, ""}] ->
        letters = Map.take(pen, [:letters])
        if codes in ["", "0"], do: letters, else: Map.put(letters, {:style, sgr}, sgr)

      {39, _} ->
        Map.delete(pen, :color)

      {49, _} ->
        Map.delete(pen, :background)

      {59, _} ->
        Map.delete(pen, :underline)

      {code, _} when code in 30..38 or code in 90..97 ->
        Map.put(pen, :color, sgr)

      {code, _} when code in 40..48 or code in 100..107 ->
        Map.put(pen, :background, sgr)

      {58, _} ->
        Map.put(pen, :underline, sgr)

      _style ->
        Map.put(pen, {:style, sgr}, sgr)
    end
  end
end
