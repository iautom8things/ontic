defmodule Ontic.Archive.Freeze.Verified do
  @moduledoc "Content-addressed archives on storage without user immutable flags."
  @behaviour Ontic.Archive.Freeze
  alias Ontic.Archive.Storage

  @impl Ontic.Archive.Freeze
  def freeze(path) do
    with {:ok, _} <- verify(path, Path.basename(path)), do: :ok
  end

  def verify(path, expected) do
    Storage.open(path, fn io, stat ->
      case Ontic.Archive.hash_file(io) do
        {:ok, ^expected} -> {:ok, stat}
        {:ok, _} -> {:error, :changed}
        error -> error
      end
    end)
  end

  @impl Ontic.Archive.Freeze
  def thaw(_path), do: :ok

  # An unlinked private copy lets the parser consume exactly the bytes hashed.
  def snapshot(file, fun) do
    Storage.open(file.path, fn source, stat ->
      if stat.size == file.size do
        scratch(fn io ->
          with :ok <- copy(source, io, stat.size, file.sha256, :crypto.hash_init(:sha256)),
               {:ok, 0} <- :file.position(io, :bof) do
            fun.(io)
          end
        end)
      else
        {:error, :changed}
      end
    end)
  end

  defp scratch(fun) do
    dir = Path.join(Ontic.Paths.cache_dir(), "archive-reads")
    path = Path.join(dir, Ecto.UUID.generate())

    with :ok <- Storage.private_directory(dir) do
      Storage.create(path, 0o600, fn io, id ->
        try do
          with :ok <- Storage.remove(path, id), do: fun.(io)
        after
          Storage.remove(path, id)
        end
      end)
    end
  end

  defp copy(source, io, left, expected, hash) do
    case :file.read(source, min(65_536, left + 1)) do
      {:ok, bytes} when byte_size(bytes) <= left ->
        with :ok <- :file.write(io, bytes) do
          copy(source, io, left - byte_size(bytes), expected, :crypto.hash_update(hash, bytes))
        end

      :eof when left == 0 ->
        if Base.encode16(:crypto.hash_final(hash), case: :lower) == expected,
          do: :ok,
          else: {:error, :changed}

      {:error, _} = error ->
        error

      _ ->
        {:error, :changed}
    end
  end
end
