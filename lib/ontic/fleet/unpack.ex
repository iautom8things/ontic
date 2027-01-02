defmodule Ontic.Fleet.Unpack do
  @moduledoc """
  Unpacks what a linked machine sent, and stops as soon as it is longer than it may be. A few
  kilobytes can unpack to more than this machine has memory for.
  """

  @type unpacked :: {:ok, binary()} | :too_large | :damaged

  @doc "`packed` by zstd, when it unpacks to at most `most` bytes."
  @spec zstd(binary(), non_neg_integer()) :: unpacked()
  def zstd(packed, most) do
    {:ok, context} = :zstd.context(:decompress)

    try do
      collect(packed, most, [], fn data ->
        case :zstd.stream(context, data) do
          {:continue, rest, out} ->
            {:more, rest, out}

          # What is left in it now is at most a block.
          {:continue, out} ->
            {:done, last} = :zstd.finish(context, "")
            {:done, [out | last]}
        end
      end)
    rescue
      _damaged in ErlangError -> :damaged
    after
      :zstd.close(context)
    end
  end

  @doc "`packed` by gzip, when it unpacks to at most `most` bytes."
  @spec gzip(binary(), non_neg_integer()) :: unpacked()
  def gzip(packed, most) do
    z = :zlib.open()

    try do
      # 16 more than the window says gzip, and :reset takes several in a row, as :zlib.gunzip/1.
      :ok = :zlib.inflateInit(z, 16 + 15, :reset)

      collect(packed, most, [], fn data ->
        case :zlib.safeInflate(z, data) do
          {:continue, out} ->
            {:more, [], out}

          {:finished, out} ->
            :ok = :zlib.inflateEnd(z)
            {:done, out}
        end
      end)
    rescue
      _damaged in ErlangError -> :damaged
    after
      :zlib.close(z)
    end
  end

  defp collect(data, left, all, step) do
    {more?, rest, out} =
      case step.(data) do
        {:more, rest, out} -> {true, rest, out}
        {:done, out} -> {false, nil, out}
      end

    left = left - IO.iodata_length(out)

    cond do
      left < 0 -> :too_large
      more? -> collect(rest, left, [all | out], step)
      true -> {:ok, IO.iodata_to_binary([all | out])}
    end
  end
end
