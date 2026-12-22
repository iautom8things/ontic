defmodule Ontic.Harness.History.Backward do
  @moduledoc "Shared byte cursors and backward reads for JSONL history."

  @chunk_size 64 * 1024

  def matches?(line, pattern), do: :binary.match(line, pattern) != :nomatch

  def newer?(at, %DateTime{} = from) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, time, _offset} -> DateTime.compare(time, from) == :gt
      _ -> false
    end
  end

  def newer?(_at, _from), do: false

  @doc """
  Read the latest ten turns, extending to the visit mark up to forty. The
  decoder identifies prompt records and can supply a group for prompt chunks.
  The cursor is the byte offset of the oldest prompt on the page.
  """
  def window(path, before, from, decode, byte_limit \\ nil) do
    initial = %{
      records: [],
      pending: nil,
      prompts: 0,
      complete: nil,
      boundary: nil,
      seen: MapSet.new()
    }

    reduce = fn line, offset, stop, page ->
      record = decode.(line, offset)
      advance(record, offset, stop, page, from, byte_limit)
    end

    next_chunk = fn page, bytes ->
      cond do
        page.boundary -> halt(page, page.boundary)
        byte_limit && bytes >= byte_limit && page.complete -> halt(page, page.complete)
        true -> :cont
      end
    end

    with {:ok, page, cursor, bytes} <- fold(path, before, initial, reduce, next_chunk) do
      prompts = page.prompts + if(page.pending, do: 1, else: 0)
      {:ok, page.records, %{prompts: prompts, cursor: cursor, bytes: bytes}}
    end
  end

  defp advance(nil, _offset, _stop, page, _from, _limit), do: {:cont, page}

  defp advance(
         {:prompt, {:chunks, group}, at, record},
         offset,
         _stop,
         %{pending: {{:chunks, group}, _at, _previous}} = page,
         _from,
         _limit
       ) do
    {:cont, %{page | records: [record | page.records], pending: {{:chunks, group}, at, offset}}}
  end

  defp advance(record, offset, stop, page, from, limit) do
    page = finish_prompt(page, from)

    case record do
      {:prompt, key, at, data} ->
        cond do
          MapSet.member?(page.seen, key) ->
            {:cont, prepend(page, data)}

          page.boundary != nil ->
            halt(page, page.boundary)

          match?({:chunks, _}, key) ->
            {:cont, %{prepend(page, data) | pending: {key, at, offset}}}

          true ->
            page = prepend(page, data)
            page = finish_prompt(%{page | pending: {key, at, offset}}, from)

            if limit && stop - offset >= limit,
              do: {:halt, page, if(offset > 0, do: offset)},
              else: {:cont, page}
        end

      {:record, data} ->
        {:cont, prepend(page, data)}
    end
  end

  defp prepend(page, record), do: %{page | records: [record | page.records]}

  defp finish_prompt(%{pending: nil} = page, _from), do: page

  defp finish_prompt(%{pending: {key, at, offset}} = page, from) do
    prompts = page.prompts + 1

    complete = {offset, page.records}
    boundary = if prompts == 40 or (prompts >= 10 and not newer?(at, from)), do: complete
    seen = if match?({:unique, _}, key), do: MapSet.put(page.seen, key), else: page.seen

    %{page | pending: nil, prompts: prompts, complete: complete, boundary: boundary, seen: seen}
  end

  defp halt(page, {offset, records}), do: {:halt, %{page | records: records}, offset}

  @doc """
  Fold lines from the end of a file in 64 KiB reads. The reducer can stop at
  a byte cursor. Partial lines stay as iodata until their newline turns up.
  """
  def fold(path, before, acc, reduce),
    do: fold(path, before, acc, reduce, fn _acc, _bytes -> :cont end)

  defp fold(path, before, acc, reduce, next_chunk) do
    with {:ok, file} <- :file.open(path, [:read, :binary, :raw]) do
      try do
        with {:ok, size} <- :file.position(file, :eof) do
          stop = min(before || size, size)
          reducer = fn line, offset, acc -> reduce.(line, offset, stop, acc) end
          chunks(file, stop, [], acc, reducer, next_chunk, 0)
        end
      after
        :file.close(file)
      end
    end
  end

  defp chunks(_file, 0, carry, acc, reduce, _next_chunk, bytes) do
    case reduce.(IO.iodata_to_binary(carry), 0, acc) do
      {:cont, acc} -> {:ok, acc, nil, bytes}
      {:halt, acc, cursor} -> {:ok, acc, cursor, bytes}
    end
  end

  defp chunks(file, stop, carry, acc, reduce, next_chunk, bytes) do
    case next_chunk.(acc, bytes) do
      :cont -> read_chunk(file, stop, carry, acc, reduce, next_chunk, bytes)
      {:halt, acc, cursor} -> {:ok, acc, cursor, bytes}
    end
  end

  defp read_chunk(file, stop, carry, acc, reduce, next_chunk, bytes) do
    start = max(0, stop - @chunk_size)

    case :file.pread(file, start, stop - start) do
      {:ok, chunk} when byte_size(chunk) == stop - start ->
        bytes = bytes + byte_size(chunk)
        [first | rest] = :binary.split(chunk, "\n", [:global])

        case Enum.reverse(rest) do
          [] ->
            chunks(file, start, [first | carry], acc, reduce, next_chunk, bytes)

          [last | lines] ->
            last_line = if carry == [], do: last, else: IO.iodata_to_binary([last | carry])

            case reduce_lines([last_line | lines], stop + IO.iodata_length(carry), acc, reduce) do
              {:cont, acc} -> chunks(file, start, [first], acc, reduce, next_chunk, bytes)
              {:halt, acc, cursor} -> {:ok, acc, cursor, bytes}
            end
        end

      {:error, reason} ->
        {:error, reason}

      _short_read ->
        {:error, :eof}
    end
  end

  defp reduce_lines([], _stop, acc, _reduce), do: {:cont, acc}

  defp reduce_lines([line | rest], stop, acc, reduce) do
    start = stop - byte_size(line)

    case reduce.(line, start, acc) do
      {:cont, acc} -> reduce_lines(rest, start - 1, acc, reduce)
      halted -> halted
    end
  end
end
