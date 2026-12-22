defmodule Ontic.Archive.Storage do
  @moduledoc "Check archive ancestry and bind file operations to the inode we opened."

  def directory(dir, create? \\ false) do
    case Path.split(dir) do
      ["/" | parts] ->
        Enum.reduce_while(parts, "/", fn part, parent ->
          next = Path.join(parent, part)

          case directory_entry(next, create?) do
            :ok -> {:cont, next}
            error -> {:halt, error}
          end
        end)
        |> case do
          ^dir -> :ok
          {:error, _} = error -> error
          _ -> {:error, :changed}
        end

      _ ->
        {:error, :changed}
    end
  end

  defp directory_entry(dir, create?) do
    if Path.basename(dir) == "..", do: {:error, :changed}, else: ensure_directory(dir, create?)
  end

  defp ensure_directory(dir, create?) do
    case File.lstat(dir) do
      {:ok, %{type: :directory}} ->
        :ok

      {:error, :enoent} when create? ->
        case File.mkdir(dir) do
          result when result in [:ok, {:error, :eexist}] -> directory_entry(dir, false)
          error -> error
        end

      # macOS exposes its system temporary roots through these two links.
      {:ok, %{type: :symlink}} when dir in ["/var", "/tmp"] ->
        if :os.type() == {:unix, :darwin} and File.read_link(dir) == {:ok, "private" <> dir},
          do: :ok,
          else: {:error, :changed}

      {:ok, _} ->
        {:error, :changed}

      error ->
        error
    end
  end

  def identity(stat), do: {stat.major_device, stat.minor_device, stat.inode}

  def descriptor(io) do
    with {:ok, record} <- :file.read_file_info(io, time: :posix) do
      case File.Stat.from_record(record) do
        %{type: :regular} = stat -> {:ok, stat}
        _ -> {:error, :changed}
      end
    end
  end

  def stat(path) do
    with :ok <- directory(Path.dirname(path)),
         {:ok, stat} <- File.lstat(path, time: :posix) do
      if stat.type == :regular, do: {:ok, stat}, else: {:error, :changed}
    end
  end

  def check(path, id) do
    with {:ok, stat} <- stat(path) do
      if identity(stat) == id, do: :ok, else: {:error, :changed}
    end
  end

  # Keep the descriptor open for the whole operation. A renamed or replaced
  # path must never redirect chmod to a different file.
  def chmod(io, mode), do: File.chmod(fd_path(io), mode)

  defp fd_path(io) do
    <<fd::native-32>> = :prim_file.get_handle(io)
    root = if :os.type() == {:unix, :linux}, do: "/proc/self/fd", else: "/dev/fd"
    Path.join(root, Integer.to_string(fd))
  end

  defp with_directory(dir, fun) do
    with {:ok, %{type: :directory} = before} <- File.lstat(dir),
         {:ok, io} <- :file.open(dir, [:raw, :binary, :read, :directory]) do
      try do
        with {:ok, record} <- :file.read_file_info(io),
             true <- identity(File.Stat.from_record(record)) == identity(before) do
          anchor = if :os.type() == {:unix, :linux}, do: fd_path(io), else: dir
          fun.(io, anchor)
        else
          false -> {:error, :changed}
          error -> error
        end
      after
        :file.close(io)
      end
    else
      {:ok, _} -> {:error, :changed}
      error -> error
    end
  end

  def private_directory(dir) do
    with :ok <- directory(dir, true) do
      with_directory(dir, fn io, _ -> chmod(io, 0o700) end)
    end
  end

  def remove(path, id), do: claim(path, id, fn held, _ -> File.rm(held) end)

  def place(part, path, id) do
    claim(part, id, fn held, parent ->
      # The final name must be new. A failed link discards only our part.
      result = File.ln(held, Path.join(parent, Path.basename(path)))

      case File.rm(held) do
        :ok -> result
        {:error, reason} when result == :ok -> {:placed, reason}
        _ -> result
      end
    end)
  end

  # POSIX has no unlink-if-inode-matches. Claim the entry by rename into
  # a private directory, then inspect what moved before linking or unlinking.
  defp claim(path, id, fun) do
    with :ok <- check(path, id) do
      with_directory(Path.dirname(path), fn _, parent ->
        claim_from(Path.join(parent, Path.basename(path)), parent, id, fun)
      end)
    end
  end

  defp claim_from(source, parent, id, fun) do
    dir = Path.join(parent, claim_name(id))

    with :ok <- File.mkdir(dir) do
      try do
        with_directory(dir, fn io, anchor ->
          held = Path.join(anchor, "entry")

          with :ok <- chmod(io, 0o700),
               :ok <- File.rename(source, held),
               :ok <- verify_claim(held, source, id) do
            fun.(held, parent)
          end
        end)
      after
        File.rmdir(dir)
      end
    end
  end

  # Persist the expected identity before rename. If restoration of a swapped
  # entry failed, the mismatch survives a crash and the sweep leaves it alone.
  @doc false
  def claim_name({dev, minor, inode}) do
    ".remove-#{Ecto.UUID.generate()}-#{dev}-#{minor}-#{inode}"
  end

  @claim ~r/\A\.remove-([0-9a-f-]{36})-(\d+)-(\d+)-(\d+)\z/
  @claim_grace 300

  def recover_claims(parent, names, before) do
    cutoff = min(System.os_time(:second) - @claim_grace, before)

    for name <- names,
        [uuid, dev, minor, inode] <- [Regex.run(@claim, name, capture: :all_but_first)],
        {:ok, ^uuid} <- [Ecto.UUID.cast(uuid)],
        dir = Path.join(parent, name),
        {:ok, %{type: :directory, mtime: mtime, mode: mode}} <- [File.lstat(dir, time: :posix)],
        mtime < cutoff and Bitwise.band(mode, 0o777) == 0o700,
        id = {String.to_integer(dev), String.to_integer(minor), String.to_integer(inode)},
        :ok <- [recover_claim(dir, id, cutoff)],
        do: dir
  end

  defp recover_claim(dir, id, cutoff) do
    result =
      with_directory(dir, fn _, anchor ->
        held = Path.join(anchor, "entry")

        case File.ls(anchor) do
          {:ok, []} ->
            :ok

          {:ok, ["entry"]} ->
            with {:ok, %{type: :regular, mtime: mtime} = stat} when mtime < cutoff <-
                   File.lstat(held, time: :posix),
                 true <- identity(stat) == id do
              # A sibling claim stays visible to the next sweep if recovery crashes.
              with_directory(Path.dirname(dir), fn _, parent ->
                claim_from(held, parent, id, fn reclaimed, _ -> File.rm(reclaimed) end)
              end)
            end

          _ ->
            :skip
        end
      end)

    with :ok <- result, do: File.rmdir(dir)
  end

  defp verify_claim(held, source, id) do
    with {:ok, stat} <- File.lstat(held) do
      if stat.type == :regular and identity(stat) == id do
        :ok
      else
        # Restore without replacing a new occupant. On conflict retain
        # the unexpected entry for manual recovery.
        with :ok <- File.ln(held, source), do: File.rm(held)
        {:error, :changed}
      end
    end
  end

  def open(path, fun) do
    with {:ok, before} <- stat(path),
         {:ok, io} <- :file.open(path, [:raw, :read, :binary, :read_ahead]) do
      try do
        with {:ok, stat} <- descriptor(io),
             true <- identity(stat) == identity(before),
             :ok <- check(path, identity(stat)) do
          fun.(io, stat)
        else
          false -> {:error, :changed}
          error -> error
        end
      after
        :file.close(io)
      end
    end
  end

  def create(path, mode, fun) do
    with :ok <- directory(Path.dirname(path)),
         {:ok, io} <- :file.open(path, [:exclusive, :read, :write, :binary, :raw]) do
      try do
        with {:ok, stat} <- descriptor(io) do
          id = identity(stat)

          with :ok <- check(path, id),
               :ok <- chmod(io, mode),
               :ok <- check(path, id) do
            fun.(io, id)
          else
            error ->
              remove(path, id)
              error
          end
        end
      after
        :file.close(io)
      end
    end
  end
end
