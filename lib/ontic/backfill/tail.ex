defmodule Ontic.Backfill.Tail do
  @moduledoc """
  The new part of a grown session, for a repo backfill
  (ontic.repo_backfill.grown_tail). A session file only grows, so once the
  archive holds its first bytes, importing it again takes only what came
  after them, as a part of its own named after its start offset
  (`Ontic.Archive.session_name/6`).

    * `covered/1` folds the parts the archive holds of one session
      (`parts/2`), in offset order, into the bytes they cover from 0 with
      no gap.
    * `prefix/2` picks where the new part starts: the end of the covered
      bytes when they end on a newline, else just after their last newline,
      so an old import that stopped mid-line is read again from that
      line's start. It answers that offset and the sha256 of the archive's
      bytes before it. A Grok part starts only after a `turn_completed`
      line, since the Grok fold drops a tool update whose call it never
      saw.
    * `stage/4` checks a session file's bytes before that offset against
      the sha256 and copies its whole lines after it into a staging file.
      This host's import and a peer's fetch route both cut the same way
      (`whole_lines/3`).

  It refuses with `:changed` when the earlier bytes differ, `:nothing_new`
  when no whole line follows the offset, `:mid_turn` for a Grok session
  whose archived part ends inside a turn, and `:missing` when an archived
  part's file is gone or shorter than the archive records; `message/1`
  words each.
  """
  import Ecto.Query, only: [from: 2]
  import Ontic.Repo.Dialect, only: [contains: 2]

  alias Ontic.{Archive, Repo}
  alias Ontic.Archive.ArchiveFile
  alias Ontic.Harness.Grok.Store

  @read_bytes 65_536
  @turn_window 1_048_576

  @type part :: %{offset: non_neg_integer(), size: non_neg_integer(), path: Path.t()}
  @type refusal :: :changed | :nothing_new | :mid_turn | :missing

  @doc """
  The parts of session `{host, harness, profile, session_id}` that
  project `project_id`'s archive holds, in offset order.
  """
  @spec parts(String.t(), {String.t(), atom(), String.t(), String.t()}) :: [part()]
  def parts(project_id, {host, harness, profile, id}) do
    Repo.all(
      from f in ArchiveFile,
        where: f.project_id == ^project_id and contains(f.name, ^"__#{id}"),
        select: {f.name, f.size, f.path, f.sha256}
    )
    |> Enum.flat_map(fn {name, size, path, sha} ->
      case Archive.parse_session_span(name) do
        {^host, ^harness, ^profile, ^id, offset} ->
          [%{offset: offset, size: size || 0, path: path, sha256: sha}]

        _other ->
          []
      end
    end)
    |> Enum.sort_by(& &1.offset)
  end

  @doc "The bytes from 0 that `parts` cover with no gap."
  @spec covered([%{offset: non_neg_integer(), size: non_neg_integer()}]) :: non_neg_integer()
  def covered(parts) do
    parts
    |> Enum.sort_by(& &1.offset)
    |> Enum.reduce(0, fn %{offset: off, size: size}, covered ->
      if off <= covered, do: max(covered, off + size), else: covered
    end)
  end

  @doc """
  Where the new part of a session whose archived `parts` are given
  starts, and the sha256 of the archive's bytes before it:
  `{:ok, %{offset:, prefix_sha256:}}`, or `{:error, :mid_turn}` for a
  Grok session whose archived bytes end inside a turn, `{:error,
  :changed}` when they hold no whole line, or `{:error, :missing}` when a
  part's file is gone or shorter than its recorded size.
  """
  @spec prefix([part()], atom()) ::
          {:ok, %{offset: pos_integer(), prefix_sha256: String.t()}} | {:error, refusal()}
  def prefix(parts, harness) do
    parts = Enum.sort_by(parts, & &1.offset)

    open_parts(parts, [], harness)
  end

  defp open_parts([part | rest], opened, harness) do
    case ArchiveFile.open(Map.put_new(part, :sha256, nil), fn io ->
           open_parts(rest, [Map.put(part, :io, io) | opened], harness)
         end) do
      {:error, reason} when reason in [:mid_turn, :changed] -> {:error, reason}
      {:error, _} -> {:error, :missing}
      result -> result
    end
  end

  defp open_parts([], opened, harness) do
    parts = Enum.reverse(opened)

    with {:ok, cut} <- cut(parts, covered(parts)),
         :ok <- turn_done(harness, parts, cut),
         {:ok, sha} <- hash_parts(parts, cut) do
      {:ok, %{offset: cut, prefix_sha256: sha}}
    end
  end

  # Just after the last newline at or before `covered`.
  defp cut(_parts, 0), do: {:error, :changed}

  defp cut(parts, covered) do
    lo = max(covered - @read_bytes, 0)

    with {:ok, bytes} <- read(parts, lo, covered) do
      case :binary.matches(bytes, "\n") do
        [] when lo == 0 -> {:error, :changed}
        [] -> cut(parts, lo)
        matches -> {:ok, lo + elem(List.last(matches), 0) + 1}
      end
    end
  end

  # A Grok part starts after a finished turn: the last update before the
  # cut that the fold reads must be turn_completed. Lines the fold skips,
  # such as a session_end hook_execution, do not count.
  defp turn_done(:grok, parts, cut) do
    lo = max(cut - @turn_window, 0)

    with {:ok, bytes} <- read(parts, lo, cut) do
      lines = String.split(bytes, "\n")
      lines = if lo > 0, do: tl(lines), else: lines

      lines
      |> Enum.reverse()
      |> Enum.find_value(&Store.decode_line(&1, 0))
      |> case do
        {"turn_completed", _update, _message_id, _at, _offset} -> :ok
        _ -> {:error, :mid_turn}
      end
    end
  end

  defp turn_done(_harness, _parts, _cut), do: :ok

  # The bytes [from, to) of the session as `parts` hold them, each byte
  # from the first part that covers it, or `{:error, :missing}` when a
  # part's file is gone or ends before its recorded size.
  defp read(parts, from, to) do
    parts
    |> segments(from, to)
    |> Enum.reduce_while({:ok, []}, fn {part, at, length}, {:ok, acc} ->
      case :file.pread(part.io, at, length) do
        {:ok, bytes} when byte_size(bytes) == length -> {:cont, {:ok, [acc | bytes]}}
        _short_or_gone -> {:halt, {:error, :missing}}
      end
    end)
    |> case do
      {:ok, iodata} -> {:ok, IO.iodata_to_binary(iodata)}
      error -> error
    end
  end

  defp segments(parts, from, to) do
    parts
    |> Enum.reduce({from, []}, fn part, {pos, acc} ->
      stop = min(part.offset + part.size, to)

      if part.offset <= pos and pos < stop,
        do: {stop, [{part, pos - part.offset, stop - pos} | acc]},
        else: {pos, acc}
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  defp hash_parts(parts, cut) do
    parts
    |> segments(0, cut)
    |> Enum.reduce_while({:ok, :crypto.hash_init(:sha256)}, fn {part, at, length}, {:ok, hash} ->
      case hash_range(part.io, at, length, hash) do
        {:ok, hash} -> {:cont, {:ok, hash}}
        _short_or_gone -> {:halt, {:error, :missing}}
      end
    end)
    |> case do
      {:ok, hash} -> {:ok, hex(hash)}
      error -> error
    end
  end

  @doc """
  Whether the first `offset` bytes of the file at `path` hash to
  `prefix_sha256`: `:ok` or `{:error, :changed}`.
  """
  @spec check_prefix(Path.t(), non_neg_integer(), String.t()) :: :ok | {:error, :changed}
  def check_prefix(path, offset, prefix_sha256) do
    with {:ok, io} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        case hash_range(io, 0, offset, :crypto.hash_init(:sha256)) do
          {:ok, hash} -> if hex(hash) == prefix_sha256, do: :ok, else: {:error, :changed}
          _short -> {:error, :changed}
        end
      after
        :file.close(io)
      end
    else
      _ -> {:error, :changed}
    end
  end

  defp hash_range(_io, _at, left, hash) when left <= 0, do: {:ok, hash}

  defp hash_range(io, at, left, hash) do
    case :file.pread(io, at, min(left, @read_bytes)) do
      {:ok, bytes} ->
        hash_range(io, at + byte_size(bytes), left - byte_size(bytes), hash_update(hash, bytes))

      _eof ->
        :short
    end
  end

  defp hash_update(hash, bytes), do: :crypto.hash_update(hash, bytes)

  @doc """
  The bytes of the file at `path` from `from` up to `size`, cut after
  their last newline: `{:ok, length, sha256}`. A session still being
  written arrives as whole JSONL lines, and those bytes stay as they are
  while they are sent, since the file only grows.
  """
  @spec whole_lines(Path.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, non_neg_integer(), String.t()} | {:error, term()}
  def whole_lines(path, from, size) do
    with {:ok, io} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        lines(io, size - from, from, :crypto.hash_init(:sha256), 0, "")
      after
        :file.close(io)
      end
    end
  end

  defp lines(_io, left, _at, done, length, _pending) when left <= 0,
    do: {:ok, length, hex(done)}

  defp lines(io, left, at, done, length, pending) do
    case :file.pread(io, at, min(left, @read_bytes)) do
      {:ok, bytes} ->
        {done, length, pending} =
          case :binary.matches(bytes, "\n") do
            [] ->
              {done, length, pending <> bytes}

            matches ->
              {cut, 1} = List.last(matches)
              whole = pending <> binary_part(bytes, 0, cut + 1)
              rest = binary_part(bytes, cut + 1, byte_size(bytes) - cut - 1)
              {hash_update(done, whole), length + byte_size(whole), rest}
          end

        lines(io, left - byte_size(bytes), at + byte_size(bytes), done, length, pending)

      :eof ->
        {:ok, length, hex(done)}

      error ->
        error
    end
  end

  @doc """
  Copies the whole lines of the file at `source` after byte `offset` into
  `dest`, which must not exist, once its bytes before `offset` hash to
  `prefix_sha256`: `{:ok, %{sha256:, size:}}` of the copy, or
  `{:error, :changed | :nothing_new | term}` with nothing left at `dest`.
  """
  @spec stage(Path.t(), pos_integer(), String.t(), Path.t()) ::
          {:ok, %{sha256: String.t(), size: pos_integer()}} | {:error, term()}
  def stage(source, offset, prefix_sha256, dest) do
    with {:ok, %File.Stat{size: size}} <- File.stat(source),
         true <- size >= offset || {:error, :changed},
         :ok <- check_prefix(source, offset, prefix_sha256),
         {:ok, length, sha} <- whole_lines(source, offset, size),
         true <- length > 0 || {:error, :nothing_new},
         :ok <- copy(source, offset, length, dest) do
      {:ok, %{sha256: sha, size: length}}
    end
  end

  defp copy(source, offset, length, dest) do
    File.mkdir_p!(Path.dirname(dest))

    result =
      with {:ok, src} <- :file.open(source, [:read, :raw, :binary]),
           {:ok, out} <- open_new(dest, src) do
        try do
          pump(src, out, offset, length)
        after
          :file.close(src)
          :file.close(out)
        end
      end

    if result != :ok, do: File.rm(dest)
    result
  end

  defp open_new(dest, src) do
    case :file.open(dest, [:write, :raw, :binary, :exclusive]) do
      {:ok, out} ->
        {:ok, out}

      error ->
        :file.close(src)
        error
    end
  end

  defp pump(_src, _out, _at, left) when left <= 0, do: :ok

  defp pump(src, out, at, left) do
    with {:ok, bytes} <- :file.pread(src, at, min(left, @read_bytes)),
         :ok <- :file.write(out, bytes) do
      pump(src, out, at + byte_size(bytes), left - byte_size(bytes))
    else
      :eof -> {:error, :changed}
      error -> error
    end
  end

  @doc "How a refused tail import reads in the import's report."
  @spec message(refusal()) :: String.t()
  def message(:changed),
    do: "Earlier bytes of this session changed, so Ontic cannot import just the new part."

  def message(:nothing_new), do: "Nothing new past that offset."

  def message(:mid_turn),
    do: "Wait for this Grok turn to finish before importing its new part."

  def message(:missing),
    do:
      "The archived copy of this session is missing or cut short, so Ontic cannot import just the new part."

  defp hex(hash), do: hash |> :crypto.hash_final() |> Base.encode16(case: :lower)
end
