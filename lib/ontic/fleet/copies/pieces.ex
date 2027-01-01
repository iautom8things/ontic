defmodule Ontic.Fleet.Copies.Pieces do
  @moduledoc """
  A file as pieces of 4 MiB, the last one shorter, each known by its sha256. Both machines of a
  copy count this way, so a file of any size goes on where it stopped: a piece that is there
  does not go again, and a file that grew changes its last piece and adds new ones.
  """

  @bytes 4 * 1024 * 1024

  @doc "The bytes of a whole piece."
  @spec bytes() :: pos_integer()
  def bytes, do: @bytes

  @doc "How many pieces a file of `size` bytes has."
  @spec count(non_neg_integer()) :: non_neg_integer()
  def count(size), do: div(size + @bytes - 1, @bytes)

  @doc "How many bytes piece `n` of a file of `size` bytes has, the first being 0."
  @spec length(non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def length(n, size), do: (size - n * @bytes) |> min(@bytes) |> max(0)

  @doc "The sha256 of up to `most` pieces from piece `from` on, of the first `size` bytes at `path`."
  @spec hashes(Path.t(), non_neg_integer(), non_neg_integer(), pos_integer()) ::
          {:ok, [String.t()]} | {:error, :short | File.posix()}
  def hashes(path, from, size, most) do
    with_file(path, fn file ->
      from..(min(count(size), from + most) - 1)//1
      |> Enum.reduce_while({:ok, []}, fn n, {:ok, hashes} ->
        case at(file, n, size) do
          {:ok, piece} -> {:cont, {:ok, [sha(piece) | hashes]}}
          error -> {:halt, error}
        end
      end)
      |> then(&with({:ok, hashes} <- &1, do: {:ok, Enum.reverse(hashes)}))
    end)
  end

  @doc "Piece `n` of the first `size` bytes at `path`."
  @spec read(Path.t(), non_neg_integer(), non_neg_integer()) ::
          {:ok, binary()} | {:error, :short | File.posix()}
  def read(path, n, size), do: with_file(path, &at(&1, n, size))

  @doc "The sha256 of `bytes`, as both machines write it."
  @spec sha(binary()) :: String.t()
  def sha(bytes), do: :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

  defp at(file, n, size) do
    length = __MODULE__.length(n, size)

    case :file.pread(file, n * @bytes, length) do
      {:ok, piece} when byte_size(piece) == length and length > 0 -> {:ok, piece}
      {:error, why} -> {:error, why}
      _shorter_or_none -> {:error, :short}
    end
  end

  defp with_file(path, fun) do
    with {:ok, file} <- :file.open(path, [:read, :raw, :binary]) do
      try do
        fun.(file)
      after
        :file.close(file)
      end
    end
  end
end
