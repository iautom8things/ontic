defmodule OnticWeb.ArchiveReader do
  @moduledoc """
  Reads a project's imported archive for its reader (ontic.handover.archive_reader_unredacted), a
  page of records at a time, straight from the frozen files. `OnticWeb.ArchiveLive` draws them, and
  `OnticWeb.LinkedArchive` sends them to the owner on a linked machine.

  The files are indexed once: each line's byte offset and uuid, with no text kept.
  """
  alias Ontic.Archive.{ArchiveFile, IndexCache}

  @page 100
  @fold 1_500

  @type index :: %{token: term(), count: non_neg_integer(), fingerprint: term()}

  @doc "How many records a page has."
  def page, do: @page

  @doc "The names of the archive's files that are not in its folder."
  @spec missing(map()) :: [String.t()]
  def missing(archive),
    do: for(file <- sorted(archive), not File.regular?(file.path), do: file.name)

  @doc "The archive's index, made when there is none."
  @spec open(map()) :: {:ok, index()} | {:error, term()}
  def open(archive), do: IndexCache.open(archive.id, sorted(archive), &index/1)

  defp sorted(archive), do: Enum.sort_by(archive.files, & &1.name)

  @doc "Where the record `uuid` is, or `:error` when the archive has none."
  @spec position(index(), map(), String.t()) ::
          {:ok, non_neg_integer()} | :error | {:error, term()}
  def position(index, archive, uuid) do
    with {:ok, token} <- cache_token_for(index, archive), do: IndexCache.position(token, uuid)
  end

  @doc "The record at `i` with the blocks in `open` whole."
  @spec record(index(), map(), non_neg_integer(), MapSet.t()) :: {:ok, map()} | {:error, term()}
  def record(index, archive, i, open) do
    with {:ok, token} <- cache_token_for(index, archive),
         {:ok, {_i, {_path, _offset, _bytes, uuid}} = row} <- indexed_row(token, i),
         {:ok, [record]} <- read_group([row], archive, %{uuid => open}),
         do: {:ok, record}
  end

  ## The index

  # Each record as {file, offset, bytes, uuid}, in file order, a uuid kept
  # once. Lines decode in parallel batches; no record text is kept.
  defp index(files) do
    with {:ok, groups} <- map_ok(files, &file_entries/1) do
      groups |> Enum.concat() |> Enum.uniq_by(&elem(&1, 3))
    end
  end

  defp file_entries(file) do
    ArchiveFile.open(file, fn io -> {:ok, entries(io, file.path)} end)
  end

  defp entries(io, path) do
    ArchiveFile.lines(io)
    |> Stream.transform(0, fn line, offset -> {[{offset, line}], offset + byte_size(line)} end)
    |> Stream.chunk_every(1_000)
    |> Task.async_stream(fn batch -> Enum.flat_map(batch, &entry(path, &1)) end,
      ordered: true,
      timeout: :infinity
    )
    |> Enum.flat_map(fn {:ok, entries} -> entries end)
  end

  # The uuid is copied out of the line, so the index holds no record text.
  defp entry(path, {offset, line}) do
    case Jason.decode(line) do
      {:ok, %{"uuid" => uuid}} when is_binary(uuid) and uuid != "" ->
        [{path, offset, byte_size(line), :binary.copy(uuid)}]

      _ ->
        []
    end
  end

  ## Records

  @doc """
  The records from index `from` up to `last`, read at their indexed offsets, or `{:error, reason}`
  when a file vanished or changed since.
  """
  @spec slice(index(), map(), non_neg_integer(), non_neg_integer()) ::
          {:ok, [map()]} | {:error, term()}
  def slice(_index, _archive, from, last) when from >= last, do: {:ok, []}

  def slice(index, archive, from, last) do
    with {:ok, token} <- cache_token_for(index, archive),
         {:ok, rows} <- map_ok(from..(last - 1), &indexed_row(token, &1)) do
      rows
      |> Enum.chunk_by(fn {_i, {path, _offset, _bytes, _uuid}} -> path end)
      |> map_ok(&read_group(&1, archive, %{}))
      |> case do
        {:ok, groups} -> {:ok, Enum.concat(groups)}
        error -> error
      end
    end
  end

  defp cache_token_for(index, archive) do
    if IndexCache.present?(index.token) do
      {:ok, index.token}
    else
      files = Enum.sort_by(archive.files, & &1.name)

      with {:ok, fresh} <- IndexCache.open(archive.id, files, &index/1) do
        if fresh.fingerprint == index.fingerprint,
          do: {:ok, fresh.token},
          else: {:error, :changed}
      end
    end
  end

  defp indexed_row(token, i) do
    case IndexCache.row(token, i) do
      {:ok, row} -> {:ok, {i, row}}
      :error -> {:error, :changed}
    end
  end

  defp read_group([{_i, {path, _o, _b, _u}} | _] = group, archive, expanded) do
    file = Enum.find(archive.files, &(&1.path == path))

    ArchiveFile.open(file, fn fd ->
      map_ok(group, fn {i, {_path, offset, bytes, uuid}} ->
        with {:ok, map} <- read_record(fd, offset, bytes, uuid),
             do:
               {:ok,
                record(i, uuid, map, archive.handover_from, Map.get(expanded, uuid, MapSet.new()))}
      end)
    end)
  end

  defp read_record(fd, offset, bytes, uuid) do
    case :file.pread(fd, offset, bytes) do
      {:ok, line} when byte_size(line) == bytes ->
        case Jason.decode(line) do
          {:ok, %{"uuid" => ^uuid} = map} -> {:ok, map}
          _other -> {:error, :changed}
        end

      {:error, reason} ->
        {:error, reason}

      _short ->
        {:error, :changed}
    end
  end

  # Maps `fun` over `list` in order, stopping at the first error.
  defp map_ok(list, fun) do
    list
    |> Enum.reduce_while({:ok, []}, fn x, {:ok, acc} ->
      case fun.(x) do
        {:ok, y} -> {:cont, {:ok, [y | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      error -> error
    end
  end

  defp record(i, uuid, map, from, expanded) do
    blocks = blocks(map)

    %{
      uuid: uuid,
      n: i + 1,
      at: Ontic.Backfill.Records.parse_time(map["timestamp"]),
      who: who(map, blocks, from),
      blocks: Enum.with_index(blocks, &fold(&1, &2, expanded))
    }
  end

  defp fold(block, i, expanded) do
    count = String.length(block.text)
    folded? = block.kind == :thinking or count > @fold
    open? = MapSet.member?(expanded, i)

    text =
      cond do
        not folded? or open? -> block.text
        block.kind == :thinking -> ""
        true -> block.text |> String.slice(0, 180) |> :binary.copy()
      end

    Map.merge(block, %{text: text, count: count, index: i, folded?: folded?, open?: open?})
  end

  defp who(%{"type" => "assistant"}, _blocks, from), do: from || "Claude"

  defp who(%{"type" => "user"}, blocks, _from) do
    if blocks != [] and Enum.all?(blocks, &(&1.kind == :result)), do: "Tool result", else: "You"
  end

  defp who(%{"type" => type}, _blocks, _from) when is_binary(type), do: String.capitalize(type)
  defp who(_map, _blocks, _from), do: "Record"

  defp blocks(%{"message" => %{"content" => content}}), do: content_blocks(content)
  defp blocks(%{"summary" => text}) when is_binary(text), do: [text(text)]
  defp blocks(%{"content" => text}) when is_binary(text), do: [text(text)]
  defp blocks(%{"text" => text}) when is_binary(text), do: [text(text)]

  defp blocks(map) do
    rest =
      Map.drop(
        map,
        ~w(uuid parentUuid timestamp type sessionId cwd version gitBranch userType isSidechain)
      )

    [%{kind: :raw, title: nil, text: Jason.encode!(rest, pretty: true)}]
  end

  defp text(text), do: %{kind: :text, title: nil, text: text}

  defp content_blocks(text) when is_binary(text), do: [text(text)]
  defp content_blocks(list) when is_list(list), do: Enum.flat_map(list, &block/1)

  defp content_blocks(other),
    do: [%{kind: :raw, title: nil, text: Jason.encode!(other, pretty: true)}]

  # A block whose text or name is not a string (a null thinking, say) falls
  # through to the raw block, so it shows as the file holds it.
  defp block(%{"type" => "text", "text" => text}) when is_binary(text), do: [text(text)]

  defp block(%{"type" => "thinking", "thinking" => text}) when is_binary(text),
    do: [%{kind: :thinking, title: "Thinking", text: text}]

  defp block(%{"type" => "tool_use", "name" => name} = b) when is_binary(name),
    do: [%{kind: :tool, title: name, text: Jason.encode!(b["input"] || %{}, pretty: true)}]

  defp block(%{"type" => "tool_result"} = b),
    do: [%{kind: :result, title: "Result", text: result_text(b["content"])}]

  defp block(%{"type" => "image"}), do: [%{kind: :raw, title: nil, text: "[an image]"}]
  defp block(other), do: [%{kind: :raw, title: nil, text: Jason.encode!(other, pretty: true)}]

  defp result_text(nil), do: ""
  defp result_text(text) when is_binary(text), do: text

  defp result_text(list) when is_list(list) do
    Enum.map_join(list, "\n", fn
      %{"type" => "text", "text" => text} when is_binary(text) -> text
      %{"type" => "image"} -> "[an image]"
      other -> Jason.encode!(other)
    end)
  end

  defp result_text(other), do: Jason.encode!(other)

  @doc "Why the records could not be read, in words. `:changed` is a file that no longer fits the index."
  @spec why(term()) :: String.t()
  def why(:changed),
    do: "An archive file changed. Check the copy against the original before using it."

  def why(reason) when is_atom(reason),
    do: "Could not read the archive: #{:file.format_error(reason)}. Reload the page."

  def why(_reason), do: "Could not read the archive. Reload the page."
end
