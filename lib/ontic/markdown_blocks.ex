defmodule Ontic.MarkdownBlocks do
  @moduledoc """
  Where streamed agent text may be cut (ontic.runtime.session.req.paced_text):
  the release points `Ontic.Runtime.Session.Pace` releases a held message
  up to. It picks points only and renders nothing; the thread's render cut
  stays its own.

  A release point is
    * the line after a blank line outside a fence,
    * the line after a closing fence,
    * the start of a list item once a marker, whitespace and a non-space
      character have arrived, so a half-typed marker never counts,
    * the start of an unindented `#` heading.

  A title line (a `#` heading or a line of only bold text) holds the next
  point until a content line follows it, so a heading never shows alone.
  Nothing inside an open fence is a point, a fence opened on a list item
  ends with the item, a backtick run with a backtick later on its line is
  inline code, and a lone CR ends a line as LF and CRLF do.

  Text the pace has held too long is cut by line instead (`line_cut/3`):
  at the end of its last finished line, inside a fence too, or outside a
  fence at the last space of the line still being written. A title still
  waiting for its first line is never cut from it.

  The scan is incremental: `advance/2` reads only what arrived since the
  last call, plus the line still being written, so a message costs time
  linear in its length however it is cut. Ported from t3code's
  `apps/server/src/orchestration-v2/assistantStreaming.ts`.
  """

  # A fence opens at any indent; a backtick fence's info string holds no backtick.
  @fence ~r/\A([ \t]*)(`{3,}(?![^`\r\n]*`)|~{3,})/
  @list_marker ~r/\A(?:[-*+]|\d{1,9}[.)])/
  # A finished line that starts a list item: the marker and a space or tab.
  @item ~r/\A[ \t]*(?:[-*+]|\d{1,9}[.)])[ \t]/
  # The line still being written starts a list item once content follows the marker.
  @partial_item ~r/\A[ \t]*(?:[-*+]|\d{1,9}[.)])[ \t][ \t\r]*[^ \t\r]/
  @title ~r/\A {0,3}(?:\#{1,6}(?:[ \t]|\z)|\*\*(?:[^*]|\*(?!\*))+\*\*:?\z)/
  # An unindented heading ends the paragraph or list before it; a bold line does not.
  @heading ~r/\A\#{1,6}(?:[ \t]|\z)/

  defstruct size: 0, line_start: 0, fence: nil, point: nil, title?: false

  @typedoc """
  A scan of a growing text: the bytes read (`size`), where the line still
  being written starts, the open fence and where its opening line starts,
  the last release point among the finished lines and whether a title
  waits for its content.
  """
  @type t :: %__MODULE__{
          size: non_neg_integer(),
          line_start: non_neg_integer(),
          fence:
            nil
            | %{
                marker: String.t(),
                indent: non_neg_integer(),
                min_indent: non_neg_integer(),
                start: non_neg_integer()
              },
          point: nil | non_neg_integer(),
          title?: boolean()
        }

  @doc "A scan of no text."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  The scan extended to `text`, which starts with the text the scan last
  read. Only the new bytes and the line still being written are read.
  """
  @spec advance(t(), binary()) :: t()
  def advance(%__MODULE__{size: size} = scan, text) when byte_size(text) == size, do: scan

  def advance(%__MODULE__{size: size} = scan, text) do
    # A CR that ended the last read line and the LF after it are one line end.
    scan =
      if size > 0 and :binary.at(text, size - 1) == ?\r and :binary.at(text, size) == ?\n do
        point = if scan.point == scan.line_start, do: scan.point + 1, else: scan.point
        %{scan | point: point, line_start: size + 1}
      else
        scan
      end

    lines(scan, text, max(size, scan.line_start))
  end

  @doc """
  The last release point the scan has, as a byte offset into the text it
  read, or nil. The line still being written counts when it starts a list
  item with content.
  """
  @spec ready(t(), binary()) :: non_neg_integer() | nil
  def ready(%__MODULE__{fence: nil, title?: false, line_start: start} = scan, text)
      when start > 0 do
    if Regex.match?(@partial_item, binary_part(text, start, byte_size(text) - start)),
      do: start,
      else: scan.point
  end

  def ready(%__MODULE__{point: point}, _text), do: point

  @doc """
  Where text held too long may be cut, past byte `from`: the end of the
  last finished line, or with none, outside a fence, just past the last
  space of the line still being written. Nil when a title waits for its
  first line or nothing past `from` qualifies.
  """
  @spec line_cut(t(), binary(), non_neg_integer()) :: non_neg_integer() | nil
  def line_cut(%__MODULE__{line_start: start} = scan, _text, from) when start > from,
    do: if(scan.title?, do: nil, else: start)

  def line_cut(%__MODULE__{fence: nil}, text, from) do
    case :binary.matches(text, " ", scope: {from, byte_size(text) - from}) do
      [] -> nil
      spaces -> spaces |> List.last() |> elem(0) |> Kernel.+(1)
    end
  end

  def line_cut(_scan, _text, _from), do: nil

  @doc "Where the open fence's opening line starts, or nil outside a fence."
  @spec fence_start(t()) :: non_neg_integer() | nil
  def fence_start(%__MODULE__{fence: nil}), do: nil
  def fence_start(%__MODULE__{fence: %{start: start}}), do: start

  @doc """
  `text` split at its last release point: `{ready, rest}`, with ready
  empty when it has none.
  """
  @spec split(binary()) :: {binary(), binary()}
  def split(text) do
    case new() |> advance(text) |> ready(text) do
      nil -> {"", text}
      at -> {binary_part(text, 0, at), binary_part(text, at, byte_size(text) - at)}
    end
  end

  defp lines(scan, text, from) do
    case :binary.match(text, ["\n", "\r"], scope: {from, byte_size(text) - from}) do
      :nomatch ->
        %{scan | size: byte_size(text)}

      {at, 1} ->
        line = trim_end(text, scan.line_start, at)

        at =
          if :binary.at(text, at) == ?\r and at + 1 < byte_size(text) and
               :binary.at(text, at + 1) == ?\n,
             do: at + 1,
             else: at

        scan = scan |> line(line, at + 1) |> Map.put(:line_start, at + 1)
        lines(scan, text, at + 1)
    end
  end

  # One finished line; `next` is where the line after it starts.
  defp line(scan, line, next) do
    scan = close_list_fence(scan, line)
    start = scan.line_start

    scan =
      if scan.fence == nil and start > 0 and not scan.title? and Regex.match?(@item, line),
        do: %{scan | point: start},
        else: scan

    fence = Regex.run(@fence, line, capture: :all_but_first)
    list_fence = if scan.fence == nil and fence == nil, do: list_item_fence(line)

    cond do
      fence != nil ->
        [prefix, marker] = fence
        indent = indent(prefix)

        cond do
          scan.fence == nil ->
            fence = %{marker: marker, indent: indent, min_indent: 0, start: start}
            %{scan | fence: fence, title?: false}

          closes?(scan.fence, marker, indent, line, prefix) ->
            %{scan | fence: nil, point: next}

          true ->
            scan
        end

      list_fence != nil ->
        {marker, indent} = list_fence
        fence = %{marker: marker, indent: indent, min_indent: indent, start: start}
        %{scan | fence: fence, title?: false}

      scan.fence == nil and line == "" and start > 0 ->
        if scan.title?, do: scan, else: %{scan | point: next}

      scan.fence == nil ->
        scan =
          if start > 0 and not scan.title? and Regex.match?(@heading, line),
            do: %{scan | point: start},
            else: scan

        %{scan | title?: Regex.match?(@title, line)}

      true ->
        scan
    end
  end

  # A fence opened on a list item line ends with the item: at a line with
  # text indented less than the item's content.
  defp close_list_fence(%{fence: %{min_indent: min}} = scan, line)
       when min > 0 and line != "" do
    if indent(line) < min, do: %{scan | fence: nil}, else: scan
  end

  defp close_list_fence(scan, _line), do: scan

  # CommonMark: a closing fence uses the opener's character, at least as
  # many of them, at most three columns deeper, and no info string.
  defp closes?(fence, marker, indent, line, prefix) do
    binary_part(marker, 0, 1) == binary_part(fence.marker, 0, 1) and
      byte_size(marker) >= byte_size(fence.marker) and indent <= fence.indent + 3 and
      byte_size(line) == byte_size(prefix) + byte_size(marker)
  end

  # A fence opened after list markers ("- ```", "1. - ~~~"): its marker and
  # its content column.
  defp list_item_fence(line) do
    {i, col} = skip_indent(line, 0, 0)
    list_item_fence(line, i, col, false)
  end

  defp list_item_fence(line, i, col, matched?) do
    rest = binary_part(line, i, byte_size(line) - i)

    case Regex.run(@list_marker, rest) do
      [marker] ->
        after_marker = col + byte_size(marker)
        {i, col} = skip_indent(line, i + byte_size(marker), after_marker)

        if col == after_marker or col - after_marker > 4,
          do: nil,
          else: list_item_fence(line, i, col, true)

      nil when matched? ->
        case Regex.run(@fence, rest, capture: :all_but_first) do
          [_prefix, marker] -> {marker, col}
          nil -> nil
        end

      nil ->
        nil
    end
  end

  # Skips spaces and tabs from byte i, counting columns with 4-column tab stops.
  defp skip_indent(line, i, col) when i < byte_size(line) do
    case :binary.at(line, i) do
      ?\s -> skip_indent(line, i + 1, col + 1)
      ?\t -> skip_indent(line, i + 1, col + 4 - rem(col, 4))
      _ -> {i, col}
    end
  end

  defp skip_indent(_line, i, col), do: {i, col}

  defp indent(line), do: line |> skip_indent(0, 0) |> elem(1)

  # The line from start to stop with trailing spaces, tabs and CRs cut.
  defp trim_end(text, start, stop) when stop > start do
    case :binary.at(text, stop - 1) do
      c when c in [?\s, ?\t, ?\r] -> trim_end(text, start, stop - 1)
      _ -> binary_part(text, start, stop - start)
    end
  end

  defp trim_end(_text, _start, _stop), do: ""
end
