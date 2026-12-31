defmodule Ontic.Backfill.Reader do
  @moduledoc """
  Reads a project's frozen archive for the backfill. It opens the archive's
  own files, in name order, and streams them a line at a time, so a 250 MB
  archive reads in seconds (ontic.decision.raw_transcripts). It reads only
  the files of the archive it is given
  (ontic.backfill.archive_tools_one_archive) and keeps no index across
  archives or sessions: every read opens the files again.

    * `records/2` - every record of the archive;
    * `file_records/2` - every record of one archive file, for the
      chunker, which chunks one file at a time;
    * `chunk_records/3` - a chunk's records, in record order, read from
      the one file its items name (`"file_id"`), or from every file for a
      chunk written before chunks named their file;
    * `page/4` - one page of a chunk within the page token budget and the
      page byte cap, with the cursor of the next page;
    * `search/4` - the records that mention a phrase, capped.

  Each file is parsed on its own in its harness's format
  (`Ontic.Archive.file_harness/1`), with its session id from its name, so
  no state crosses a file boundary. A raw-line filter that skips decoding
  runs only where it is exact: a chunk's uuids appear verbatim only in a
  Claude file, and a phrase search counts Codex lines before it filters.
  Antigravity and Grok files are read whole and filtered after parsing.

  A file it cannot read answers `{:error, reason}` naming the file and why,
  never text from a record.
  """
  alias Ontic.Archive
  alias Ontic.Archive.{ArchiveFile, Import}
  alias Ontic.Backfill.{Chunk, Records}
  alias Ontic.Projects.Project

  @doc "The project's latest archive, or an error an agent can read."
  @spec archive(Project.t()) :: {:ok, Import.t()} | {:error, String.t()}
  def archive(%Project{} = project) do
    case Archive.for_project(project) do
      %Import{files: [_ | _]} = archive -> {:ok, archive}
      _ -> {:error, "#{project.name} has no imported archive yet."}
    end
  end

  @doc "The absolute paths of the archive's files, in name order."
  @spec paths(Import.t()) :: [Path.t()]
  def paths(%Import{files: files}), do: files |> Enum.sort_by(& &1.name) |> Enum.map(& &1.path)

  @doc "Every record of `archive`, compaction summaries skipped."
  @spec records(Import.t(), keyword()) :: {:ok, [Records.record()]} | {:error, String.t()}
  def records(%Import{} = archive, opts \\ []), do: read_files(files(archive), opts)

  @doc "Every record of one archive file, compaction summaries skipped."
  @spec file_records(ArchiveFile.t(), keyword()) ::
          {:ok, [Records.record()]} | {:error, String.t()}
  def file_records(%ArchiveFile{} = file, opts \\ []), do: read_files([file], opts)

  @doc """
  The records of `chunk`, in the chunk's order. Only lines that hold one of
  the chunk's uuids are decoded, and the result is cut to exactly the
  chunk's records, so a record stored twice, or a line that names a uuid
  as its parent, never repeats one. A chunk that kept only its first item
  reads its file from its first record to its last.
  """
  @spec chunk_records(Chunk.t(), Import.t(), keyword()) ::
          {:ok, [Records.record()]} | {:error, String.t()}
  def chunk_records(chunk, archive, opts \\ [])

  def chunk_records(%Chunk{items: items} = chunk, %Import{} = archive, opts) do
    if Chunk.short?(chunk),
      do: range(chunk, archive, opts),
      else: listed(items, archive, opts)
  end

  defp range(%Chunk{first_uuid: first, last_uuid: last, items: items}, archive, opts) do
    with {:ok, records} <- read_files(chunk_files(items, archive), opts) do
      {before_last, rest} =
        records |> Enum.drop_while(&(&1.uuid != first)) |> Enum.split_while(&(&1.uuid != last))

      {:ok, before_last ++ Enum.take(rest, 1)}
    end
  end

  defp listed(items, archive, opts) do
    case for(%{"id" => id} <- items, is_binary(id), do: id) do
      # An empty file's marker names its file and no record.
      [] -> {:ok, []}
      uuids -> read_chunk(uuids, items, archive, opts)
    end
  end

  defp read_chunk(uuids, items, archive, opts) do
    pattern = :binary.compile_pattern(uuids)
    claude = &(:binary.match(&1, pattern) != :nomatch)

    with {:ok, records} <-
           read_files(chunk_files(items, archive), opts, &if(&1 == :claude, do: claude)) do
      by_uuid = Map.new(records, &{&1.uuid, &1})
      {:ok, for(uuid <- uuids, record = by_uuid[uuid], do: record)}
    end
  end

  # The one file a chunk's items name, else every file of the archive.
  defp chunk_files(items, archive) do
    ids = items |> Enum.map(& &1["file_id"]) |> Enum.uniq()

    case ids do
      [id] when is_binary(id) ->
        case Enum.find(archive.files, &(&1.id == id)) do
          %ArchiveFile{} = file -> [file]
          nil -> files(archive)
        end

      _ ->
        files(archive)
    end
  end

  @doc """
  One page of `records` from `cursor` (a record uuid, or nil for the
  first page) within `budget` tokens and `bytes`, the page's records as
  JSON: `{page, next_cursor}`, where next_cursor is nil on the last page.
  The byte cap counts what the tool answers, field names, quotes and
  escapes included, so a page never reaches Claude Code's cap for a tool
  result, which would cut it short and lose next_cursor. A record larger
  than either limit fills a page alone, cut to fit and marked cut.
  """
  @spec page([Records.record()], String.t() | nil, pos_integer(), pos_integer()) ::
          {:ok, {[map()], String.t() | nil}} | {:error, String.t()}
  def page(records, cursor, budget, bytes) do
    with {:ok, rest} <- from(records, cursor) do
      # The page's brackets count as one byte up front, and each record
      # adds its JSON and one comma's byte.
      {page, rest} = take(rest, %{tokens: budget, bytes: bytes}, {0, 1}, [])
      {:ok, {page, rest |> List.first() |> then(&(&1 && &1.uuid))}}
    end
  end

  defp from(records, nil), do: {:ok, records}

  defp from(records, cursor) do
    case Enum.find_index(records, &(&1.uuid == cursor)) do
      nil -> {:error, "That cursor names no record of this chunk. Start again with no cursor."}
      i -> {:ok, Enum.drop(records, i)}
    end
  end

  defp take([], _limits, _used, page), do: {Enum.reverse(page), []}

  defp take([record | rest] = all, limits, {tokens, bytes}, page) do
    rendered = render(record)
    size = encoded(rendered) + 1

    cond do
      page == [] and (record.tokens > limits.tokens or bytes + size > limits.bytes) ->
        {[fit(record, limits)], rest}

      tokens + record.tokens <= limits.tokens and bytes + size <= limits.bytes ->
        take(rest, limits, {tokens + record.tokens, bytes + size}, [rendered | page])

      true ->
        {Enum.reverse(page), all}
    end
  end

  defp render(record),
    do: %{uuid: record.uuid, at: record.at, role: record.role, text: record.text}

  # A record alone on its page, cut to the token budget and then to the
  # byte cap; marked cut only when its text was.
  defp fit(record, limits) do
    cut =
      record
      |> render()
      |> Map.put(:text, Records.cut(record.text, limits.tokens))
      |> Map.put(:cut, true)
      |> shrink(limits.bytes - 2)

    if cut.text == record.text, do: Map.delete(cut, :cut), else: cut
  end

  # Drops the text's tail in proportion to its JSON bytes until the record
  # fits; each pass keeps fewer characters, so it ends.
  defp shrink(%{text: text} = rendered, bytes) do
    size = encoded(rendered)

    if size <= bytes or text == "" do
      rendered
    else
      chars = String.length(text)
      text_bytes = byte_size(Jason.encode!(text)) - 2
      room = max(bytes - (size - text_bytes), 0)
      keep = min(div(chars * room, max(text_bytes, 1)), chars - 1)
      shrink(%{rendered | text: String.slice(text, 0, keep)}, bytes)
    end
  end

  defp encoded(rendered), do: rendered |> Jason.encode!() |> byte_size()

  @doc """
  The records of `archive` that mention `phrase` (any case), at most
  `cap`: `{:ok, %{matches: matches, left_out: n}}`. Each match is the
  record's uuid, time, role and the text around the phrase.
  """
  @spec search(Import.t(), String.t(), pos_integer(), keyword()) ::
          {:ok, %{matches: [map()], left_out: non_neg_integer()}} | {:error, String.t()}
  def search(%Import{} = archive, phrase, cap, opts \\ []) do
    needle = String.downcase(phrase)
    {only, mentions?} = mentions(phrase)

    with {:ok, records} <-
           read_files(files(archive), opts, &if(&1 in [:claude, :codex], do: only)) do
      found = Enum.filter(records, &mentions?.(&1.text))

      matches =
        found
        |> Enum.take(cap)
        |> Enum.map(&%{uuid: &1.uuid, at: &1.at, role: &1.role, text: around(&1.text, needle)})

      {:ok, %{matches: matches, left_out: max(length(found) - cap, 0)}}
    end
  end

  # Up to 400 characters around the first mention.
  defp around(text, needle) do
    case String.split(String.downcase(text), needle, parts: 2) do
      [before, _after] -> String.slice(text, max(String.length(before) - 150, 0), 400)
      _ -> String.slice(text, 0, 400)
    end
  end

  # Two tests for a phrase, in any case: which raw lines to decode (those
  # that hold it as written or as JSON escapes it inside a string), and
  # whether a decoded record's text mentions it. An ASCII phrase uses a
  # caseless regex over the bytes, which is fast; any other phrase compares
  # downcased text.
  defp mentions(phrase) do
    escaped = phrase |> Jason.encode!() |> String.slice(1..-2//1)
    forms = Enum.uniq([phrase, escaped])

    if Regex.match?(~r/\A[[:ascii:]]*\z/, phrase) do
      line = caseless(forms)
      text = caseless([phrase])
      {&Regex.match?(line, &1), &Regex.match?(text, &1)}
    else
      forms = Enum.map(forms, &String.downcase/1)
      needle = String.downcase(phrase)

      {&(String.valid?(&1) and String.contains?(String.downcase(&1), forms)),
       &String.contains?(String.downcase(&1), needle)}
    end
  end

  # Lower case first: PCRE scans for a caseless lower-case literal several
  # times faster.
  defp caseless(forms),
    do:
      forms
      |> Enum.map_join("|", &(&1 |> String.downcase(:ascii) |> Regex.escape()))
      |> Regex.compile!("i")

  defp files(%Import{files: files}), do: Enum.sort_by(files, & &1.name)

  # Parses each file on its own, in its harness's format and with its
  # session id, in the order given; `only` names the raw-line filter a
  # format takes, or nil. A uuid two files share (a resumed Claude session
  # repeats its history) is one record. A file that is gone or unreadable
  # answers the error naming it.
  defp read_files(files, opts, only \\ fn _format -> nil end) do
    files
    |> Enum.flat_map(fn file ->
      format = Archive.file_harness(file.name)
      {session_id, offset} = span(file)

      file_opts =
        opts
        |> Keyword.merge(format: format, session_id: session_id, offset: offset)
        |> then(fn o -> if f = only.(format), do: Keyword.put(o, :only, f), else: o end)

      case ArchiveFile.open(file, &Records.parse(ArchiveFile.lines(&1), file_opts)) do
        {:error, reason} -> raise File.Error, reason: reason, path: file.name, action: "read"
        records -> records
      end
    end)
    |> Enum.uniq_by(& &1.uuid)
    |> then(&{:ok, &1})
  rescue
    error in File.Error ->
      why =
        if error.reason == :changed,
          do: "archive digest mismatch",
          else: :file.format_error(error.reason)

      {:error, "#{Path.basename(error.path)}: #{why}"}
  end

  # The file's session id and the byte offset it starts at: a tail part's
  # records take uuids scoped by its offset, so they never meet the base
  # file's.
  defp span(file) do
    case Archive.parse_session_span(file.name) do
      {_host, _harness, _profile, id, offset} -> {id, offset}
      nil -> {file.id, 0}
    end
  end
end
