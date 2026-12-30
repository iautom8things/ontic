defmodule Ontic.Fleet.Contents do
  @moduledoc """
  What came over a link to be shown here: the pictures, widgets and charts of a linked
  thread's messages (ontic.web.threads.req.linked_shown) and the images its agents made. Each is one file in
  `linked-content` below `Ontic.Paths.cache_dir/0`, named by the hash of its content, so
  what is looked at again, or shown twice, is not sent again. The machine that sends keeps a
  widget here too, packed, while the other one reads it in pieces.

  The files take at most 512 MB, the least recently used deleted first. They are a cache
  alone, and the folder can be deleted at any time.
  """

  @max_bytes 512 * 1024 * 1024
  @key ~r/\A[0-9a-f]{64}(-small|-sent)?\z/

  @doc "Where the content `key` is kept, or nil. It counts as used now."
  @spec path(String.t()) :: Path.t() | nil
  def path(key) do
    with true <- key =~ @key, [path | _] <- Path.wildcard(Path.join(dir(), key <> ".*")) do
      File.touch(path)
      path
    else
      _none -> nil
    end
  end

  @doc "The hash of `content`, its name here."
  @spec hash(iodata()) :: String.t()
  def hash(content), do: :sha256 |> :crypto.hash(content) |> Base.encode16(case: :lower)

  @doc """
  Keeps under `key` what `read` writes to the path it gets. `read` answers `{:ok, ext}` with
  the file's extension, and anything else is the answer. With `check: true` the file must
  have the hash it is named by.
  """
  @spec keep(String.t(), (Path.t() -> {:ok, String.t()} | term()), keyword()) ::
          {:ok, Path.t()} | term()
  def keep(key, read, opts \\ []) do
    if kept = path(key) do
      {:ok, kept}
    else
      File.mkdir_p!(dir())
      File.chmod(dir(), 0o700)
      temp = Path.join(dir(), "." <> Ecto.UUID.generate())

      try do
        with {:ok, ext} <- read.(temp),
             true <- (!opts[:check] or file_hash(temp) == key) || {:error, :changed},
             path = Path.join(dir(), key <> "." <> ext),
             :ok <- File.rename(temp, path) do
          trim(path)
          {:ok, path}
        end
      after
        File.rm(temp)
      end
    end
  end

  @doc "Whether the hash of the file `path` starts with the 12 or more digits `version`."
  @spec version?(Path.t(), String.t()) :: boolean()
  def version?(path, version),
    do: byte_size(version) >= 12 and String.starts_with?(file_hash(path), version)

  defp file_hash(path) do
    path
    |> File.stream!(1_048_576)
    |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
    |> :crypto.hash_final()
    |> Base.encode16(case: :lower)
  end

  # The newest file stays, whatever its size.
  defp trim(new) do
    files =
      for path <- Path.wildcard(Path.join(dir(), "*")),
          path != new,
          {:ok, %File.Stat{size: size, mtime: at}} <- [File.stat(path, time: :posix)],
          do: {at, size, path}

    {:ok, %File.Stat{size: size}} = File.stat(new)
    most = Ontic.Env.get(:linked_content_bytes, @max_bytes)

    files
    |> Enum.sort(:desc)
    |> Enum.reduce(size, fn {_at, size, path}, sum ->
      if sum + size > most, do: File.rm(path)
      sum + size
    end)

    :ok
  end

  defp dir, do: Path.join(Ontic.Paths.cache_dir(), "linked-content")
end
