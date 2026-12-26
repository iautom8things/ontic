defmodule Ontic.CommandRoutines.Log do
  @moduledoc """
  Reads what a command printed and what it wrote to ONTIC_RESULT
  (ontic.command_routines.req.log). All text comes out as valid UTF-8 with no NUL,
  colour codes or control characters, since Postgres refuses NUL. Nothing here
  screens for secrets. Whoever hands the text to an agent does.
  """
  alias Ontic.CommandRoutines.{Exec, Limits, Run}

  # A page of ordinary lines, so one endless line can't fill a page.
  @line_bytes 1024
  @least_bytes 64 * 1024
  @last_line_characters 200

  # Colours and cursor moves, window titles and links, and the short codes.
  @codes ~r/\e\[[0-?]*[ -\/]*[@-~]|\e[\]PX^_][^\a\e\n]*(?:\a|\e\\)?|\e[ -\/]*[0-~]/
  @controls ~r/[\x00-\x08\x0B-\x1F\x7F\x{80}-\x{9F}]/u

  @type tail :: %{
          text: String.t(),
          more?: boolean(),
          cut?: boolean(),
          bytes: non_neg_integer(),
          at: DateTime.t() | nil
        }

  @doc """
  The last `lines` lines of the run's log. `more?` says there are earlier ones,
  `cut?` that a flood cost the middle, `bytes` is the log's size and `at` when it
  last grew.
  """
  @spec tail(Run.t(), pos_integer()) :: tail()
  def tail(%Run{} = run, lines) do
    path = path(run)
    {size, at} = grown(path)
    cut? = File.exists?(path <> ".before")
    {text, whole?} = last_bytes(path, max(lines * @line_bytes, @least_bytes))
    all = lines(text)
    kept = Enum.take(all, -lines)

    %{
      text: Enum.join(kept, "\n"),
      more?: cut? or not whole? or length(kept) < length(all),
      cut?: cut?,
      bytes: size,
      at: if(size > 0 or cut?, do: at)
    }
  end

  @doc "The last line with text in the run's log, at most 200 characters, or nil."
  @spec last_line(Run.t()) :: String.t() | nil
  def last_line(%Run{} = run) do
    {text, _whole?} = run |> path() |> last_bytes(@least_bytes)

    text
    |> lines()
    |> Enum.reverse()
    |> Enum.find_value(fn line ->
      line = String.trim(line)
      if line != "", do: String.slice(line, 0, @last_line_characters)
    end)
  end

  @doc "What the run wrote to ONTIC_RESULT, cleaned and cut at 16 KB. Empty means quiet."
  @spec result(Run.t()) :: String.t()
  def result(%Run{} = run) do
    path = Path.join(Exec.dir(run.id, run.attempt), "result.md")
    limit = Limits.result_bytes()
    {bytes, size} = first_bytes(path, limit)
    text = bytes |> clean() |> trim()

    if size > limit or byte_size(text) > limit,
      do: cut(text, limit) <> "\n\nCut at #{div(limit, 1024)} KB. The whole text is in #{path}.",
      else: text
  end

  @doc "Text a page and either database can hold."
  @spec clean(binary()) :: String.t()
  def clean(text) do
    text
    |> String.replace_invalid()
    |> String.replace(@codes, "")
    |> last_states()
    |> String.replace(@controls, "")
  end

  # A program draws a line again after a carriage return, as a progress bar does.
  # Only its last state is worth reading.
  defp last_states(text) do
    if String.contains?(text, "\r"),
      do: text |> String.split("\n") |> Enum.map_join("\n", &last_state/1),
      else: text
  end

  defp last_state(line) do
    line |> String.split("\r") |> Enum.reverse() |> Enum.find("", &(&1 != ""))
  end

  defp lines(""), do: []
  defp lines(text), do: text |> clean() |> String.trim_trailing("\n") |> String.split("\n")

  # An indent of the first line stays, since it may be Markdown.
  defp trim(text), do: text |> String.trim_trailing() |> String.replace(~r/\A(?:[ \t]*\n)+/, "")

  defp cut(text, limit) do
    kept = binary_part(text, 0, min(limit, byte_size(text)))

    case kept |> String.split("\n") |> Enum.drop(-1) do
      [] -> kept |> String.replace_invalid("") |> trim()
      lines -> lines |> Enum.join("\n") |> trim()
    end
  end

  ## Files

  defp path(run), do: Path.join(Exec.dir(run.id, run.attempt), "output.log")

  defp grown(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular, size: size, mtime: at}} -> {size, DateTime.from_unix!(at)}
      _no_file -> {0, nil}
    end
  end

  # The last bytes of the log, whole lines only, and whether they are all of it. A
  # log that was cut a moment ago goes on in the part before the cut.
  defp last_bytes(path, count) do
    {text, whole?} = end_of(path, count)
    missing = count - byte_size(text)

    {text, whole?} =
      if missing > 0 do
        {before, whole?} = end_of(path <> ".before", missing)
        {whole_lines(before) <> text, whole?}
      else
        {text, whole?}
      end

    if whole?, do: {text, true}, else: {without_first_line(text), false}
  end

  # What came in the moment of the cut is lost, so the log may go on at another line.
  defp whole_lines(before) do
    if before == "" or String.ends_with?(before, "\n"), do: before, else: before <> "\n"
  end

  defp end_of(path, count) do
    read(path, fn file, size ->
      from = max(size - count, 0)
      {pread(file, from, count), from == 0}
    end) || {"", true}
  end

  defp first_bytes(path, count),
    do: read(path, fn file, size -> {pread(file, 0, count), size} end) || {"", 0}

  defp without_first_line(text) do
    case String.split(text, "\n", parts: 2) do
      [_part, rest] when rest != "" -> rest
      _one_line -> text
    end
  end

  # The command owns these files too, and a pipe in the place of one would never
  # answer.
  defp read(path, fun) do
    with {:ok, %File.Stat{type: :regular, size: size}} <- File.stat(path),
         {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        fun.(file, size)
      after
        :file.close(file)
      end
    else
      _no_file -> nil
    end
  end

  defp pread(file, from, count) do
    case :file.pread(file, from, count) do
      {:ok, bytes} -> bytes
      _nothing -> ""
    end
  end
end
