defmodule Ontic.Tools.Logs do
  @moduledoc """
  The logs family: Ontic's own log files, read where they lie in the log
  directory (`Ontic.Paths.logs_dir/0`, Library/Logs/ontic in the release's home)
  and returned as written (ontic.tools.logs_read_only). Neither tool takes
  a path. `file` is a name `logs.files` lists, and a name with a slash,
  a dot-dot, a symlink or anything but a regular file in that directory is
  refused, so nothing outside it is ever read. Both tools only read.

    * `logs.files` lists the directory's files, newest first, with size
      and last write.
    * `logs.read` returns one file's entries, oldest first: a line that
      starts with a time, with the lines under it, so a stack trace stays
      with its line. `pattern` keeps the entries that match (a
      case-insensitive regex; text that is no valid regex matches as
      written), `since` and `until` keep those in a time window, and
      `limit` keeps the newest (#{100} by default, at most #{500}). It
      reads at most the last 8 MB of a file and answers at most 60,000
      bytes of entries, and says how many matching entries it left out.

  For another machine the secrets are taken out of the answer, not out of what
  `pattern` searches, so whoever may read the log there can find a whole secret
  by guessing it bit by bit.

  Logger writes local clock times with no date, so an entry's day comes
  from the file's last write, counting a day back each time the clock runs
  more than an hour backwards from one entry to the next. A smaller step
  back is concurrent writers landing a few ms out of order, or the clock
  falling back at the end of summer time, not midnight. Times in and out
  are local.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.Ops.LocalZone
  alias Ontic.Tools.Status.Elsewhere

  @default_file "ontic.log"
  @default_limit 100
  @max_limit 500
  @read_cap 8_000_000
  @answer_cap 60_000
  @entry_cap 4_000

  # The largest step back in the clock that is not midnight passing.
  @wrap_ms 60 * 60 * 1000

  @stamp ~r/\A(?:(\d{4}-\d{2}-\d{2})[ T])?(\d{2}:\d{2}:\d{2}(?:\.\d{1,6})?)\b/

  @impl Ontic.Tools
  def tools do
    [
      tool(
        "logs.files",
        "List Ontic's log files, newest first, with each file's size and last write (local time). Read one with logs.read. Name instance for those of another of #{Ontic.Identity.display_name()}'s machines.",
        %{"instance" => Elsewhere.instance()}
      ),
      tool(
        "logs.read",
        "Read one of Ontic's log files, filtered by time and pattern. Returns the newest matching entries oldest first, each with its local time and text (a line with the lines under it, such as a stack trace), and how many matching entries it left out. With instance it reads one on another machine, which takes secrets out first.",
        %{
          "instance" => Elsewhere.instance(),
          "file" =>
            str(
              "A file name from logs.files. Leave it out for ontic.log, or the newest file when there is none."
            ),
          "pattern" =>
            str(
              "Keep the entries that match this case-insensitive regex, such as \"error|crash\" or a record id."
            ),
          "since" =>
            str("Keep entries at or after this time, ISO 8601, such as 2026-12-06T14:00:00Z."),
          "until" => str("Keep entries at or before this time, ISO 8601."),
          "limit" =>
            int(
              "How many of the newest matching entries to return: #{@default_limit} by default, at most #{@max_limit}."
            )
        }
      )
    ]
  end

  @impl Ontic.Tools
  def call("logs.files", args, ctx),
    do: Elsewhere.read("logs.files", args, ctx, "logs", &files/0)

  def call("logs.read", args, ctx),
    do: Elsewhere.read("logs.read", args, ctx, "logs", fn -> read(args) end)

  @doc "What `logs.files` answers here."
  @spec files() :: {:ok, map()}
  def files do
    dir = Ontic.Paths.logs_dir()

    files =
      for name <- list(dir),
          {:ok, %File.Stat{type: :regular} = stat} <- [
            File.lstat(Path.join(dir, name), time: :posix)
          ] do
        %{
          name: name,
          bytes: stat.size,
          modified: stat.mtime |> local() |> format(),
          mtime: stat.mtime
        }
      end
      |> Enum.sort_by(& &1.mtime, :desc)
      |> Enum.map(&Map.delete(&1, :mtime))

    {:ok, %{dir: dir, files: files}}
  end

  @doc "What `logs.read` answers here."
  @spec read(map()) :: {:ok, map()} | {:error, String.t()}
  def read(args) do
    dir = Ontic.Paths.logs_dir()

    with {:ok, name} <- file_name(dir, optional(args, "file")),
         {:ok, path, stat} <- regular(dir, name),
         {:ok, since} <- time(args, "since"),
         {:ok, until} <- time(args, "until"),
         {:ok, text} <- tail(path, stat.size) do
      limit = args |> integer("limit") |> clamp()
      matcher = matcher(optional(args, "pattern"))
      window? = since != nil or until != nil
      {since, until} = {local_naive(since), local_naive(until)}

      entries =
        text
        |> entries()
        |> date(stat.mtime |> local() |> NaiveDateTime.to_date())

      undated = if window?, do: Enum.count(entries, &(&1.at == nil)), else: 0

      matched =
        Enum.filter(entries, fn e ->
          in_window?(e.at, since, until, window?) and matcher.(e.text)
        end)

      shown = newest(matched, limit)

      {:ok,
       %{
         file: name,
         entries: Enum.map(shown, &%{at: &1.at && format(&1.at), text: &1.text}),
         matched: length(matched),
         left_out: length(matched) - length(shown),
         message: message(length(matched), length(shown), undated, stat.size)
       }}
    end
  end

  ## The file

  defp list(dir) do
    case File.ls(dir) do
      {:ok, names} -> names
      {:error, _reason} -> []
    end
  end

  defp file_name(dir, nil) do
    if File.regular?(Path.join(dir, @default_file)) do
      {:ok, @default_file}
    else
      case files() do
        {:ok, %{files: [%{name: name} | _]}} -> {:ok, name}
        _none -> {:error, "Ontic's log directory #{dir} holds no log file yet."}
      end
    end
  end

  defp file_name(dir, name) do
    if Path.basename(name) == name and name not in [".", ".."] and
         not String.contains?(name, ["/", "\\", <<0>>]) do
      {:ok, name}
    else
      {:error, refusal(dir, name)}
    end
  end

  # A symlink could point anywhere, so only a regular file in the
  # directory itself is read.
  defp regular(dir, name) do
    path = Path.join(dir, name)

    case File.lstat(path, time: :posix) do
      {:ok, %File.Stat{type: :regular} = stat} ->
        {:ok, path, stat}

      {:ok, _other} ->
        {:error, refusal(dir, name)}

      {:error, _reason} ->
        {:error,
         "Ontic's log directory has no file #{name}. Call logs.files to see what it holds."}
    end
  end

  defp refusal(dir, name),
    do:
      "logs.read reads only the files in Ontic's log directory, #{dir}, so it will not read #{inspect(name)}. Name a file logs.files lists."

  defp tail(path, size) do
    case File.open(path, [:read, :binary]) do
      {:ok, io} ->
        try do
          from = max(size - @read_cap, 0)

          case :file.pread(io, from, size - from) do
            {:ok, data} when from > 0 ->
              {:ok, data |> drop_partial() |> valid()}

            {:ok, data} ->
              {:ok, valid(data)}

            :eof ->
              {:ok, ""}

            {:error, reason} ->
              {:error,
               "Could not read #{Path.basename(path)}. " <>
                 Ontic.Reason.words(reason, "Reading a log")}
          end
        after
          File.close(io)
        end

      {:error, reason} ->
        {:error,
         "Could not open #{Path.basename(path)}. " <> Ontic.Reason.words(reason, "Opening a log")}
    end
  end

  defp drop_partial(data) do
    case :binary.split(data, "\n") do
      [_partial, rest] -> rest
      [_only] -> ""
    end
  end

  defp valid(data) do
    if String.valid?(data), do: data, else: :unicode.characters_to_binary(data, :latin1)
  end

  ## Entries

  @doc false
  # The entries of a log's text, oldest first: a stamped line with the
  # unstamped lines under it. Lines before the first stamp, and every line
  # of a file with none, stand alone with no time.
  def entries(text) do
    text
    |> String.split("\n")
    |> Enum.reduce([], fn
      "", acc ->
        acc

      line, acc ->
        case Regex.run(@stamp, line) do
          [_, day, clock] ->
            [%{day: day, clock: parse_clock(clock), lines: [line]} | acc]

          nil ->
            case acc do
              [%{clock: %Time{}} = e | rest] -> [%{e | lines: [line | e.lines]} | rest]
              _ -> [%{day: "", clock: nil, lines: [line]} | acc]
            end
        end
    end)
    |> Enum.reverse()
    |> Enum.map(&%{&1 | lines: Enum.reverse(&1.lines)})
  end

  @doc false
  # Gives each stamped entry its day, walking back from `last_day`, the day
  # of the file's last write: a written date wins, and a clock more than an
  # hour later than the entry after it means the day before. A written date
  # that no calendar has leaves its entry undated.
  def date(entries, last_day) do
    entries
    |> Enum.reverse()
    |> Enum.map_reduce({last_day, nil}, fn e, {day, next_clock} ->
      text = e.lines |> Enum.join("\n") |> cap()

      cond do
        e.clock == nil ->
          {%{at: nil, text: text}, {day, next_clock}}

        e.day != "" ->
          case Date.from_iso8601(e.day) do
            {:ok, day} -> {%{at: NaiveDateTime.new!(day, e.clock), text: text}, {day, e.clock}}
            {:error, _} -> {%{at: nil, text: text}, {day, next_clock}}
          end

        true ->
          day =
            if next_clock && Time.diff(e.clock, next_clock, :millisecond) > @wrap_ms,
              do: Date.add(day, -1),
              else: day

          {%{at: NaiveDateTime.new!(day, e.clock), text: text}, {day, e.clock}}
      end
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp parse_clock(clock) do
    case Time.from_iso8601(clock) do
      {:ok, time} -> time
      {:error, _} -> nil
    end
  end

  defp cap(text) do
    if byte_size(text) > @entry_cap,
      do: String.slice(text, 0, @entry_cap) <> " [cut]",
      else: text
  end

  ## Filters

  defp clamp(nil), do: @default_limit
  defp clamp(n), do: n |> max(1) |> min(@max_limit)

  defp matcher(nil), do: fn _text -> true end

  defp matcher(pattern) do
    regex =
      case Regex.compile(pattern, "iu") do
        {:ok, regex} -> regex
        {:error, _} -> Regex.compile!(Regex.escape(pattern), "iu")
      end

    &Regex.match?(regex, &1)
  end

  defp in_window?(_at, _since, _until, false), do: true
  defp in_window?(nil, _since, _until, true), do: false

  defp in_window?(at, since, until, true) do
    (since == nil or NaiveDateTime.compare(at, since) != :lt) and
      (until == nil or NaiveDateTime.compare(at, until) != :gt)
  end

  # The newest matching entries, oldest first, within the answer's bytes.
  defp newest(matched, limit) do
    matched
    |> Enum.reverse()
    |> Enum.take(limit)
    |> Enum.reduce_while({[], 0}, fn e, {acc, bytes} ->
      bytes = bytes + byte_size(e.text) + 32

      if bytes > @answer_cap and acc != [],
        do: {:halt, {acc, bytes}},
        else: {:cont, {[e | acc], bytes}}
    end)
    |> elem(0)
  end

  defp message(0, _shown, undated, _size) do
    "No entry matches." <> undated_note(undated)
  end

  defp message(matched, shown, undated, size) do
    left = matched - shown

    base =
      if left > 0,
        do:
          "The newest #{shown} of #{matched} matching entries. Narrow pattern, since or until to see older ones.",
        else: "Every matching entry is here."

    base <>
      undated_note(undated) <>
      if(size > @read_cap,
        do: " The file is over 8 MB, so only its last 8 MB were read.",
        else: ""
      )
  end

  defp undated_note(0), do: ""
  defp undated_note(n), do: " #{n} lines carry no time, so the time window left them out."

  ## Times

  defp local(posix) when is_integer(posix), do: posix |> DateTime.from_unix!() |> local()

  defp local(%DateTime{} = at) do
    case DateTime.shift_zone(at, LocalZone.name(), LocalZone) do
      {:ok, local} -> DateTime.to_naive(local)
      {:error, _} -> DateTime.to_naive(at)
    end
  end

  defp local_naive(nil), do: nil
  defp local_naive(at), do: local(at)

  defp format(%NaiveDateTime{} = at),
    do: at |> NaiveDateTime.truncate(:millisecond) |> NaiveDateTime.to_string()
end
