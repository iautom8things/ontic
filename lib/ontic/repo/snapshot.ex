defmodule Ontic.Repo.Snapshot do
  @moduledoc """
  Copies and puts back the database file of a SQLite build.

  Recent writes sit in a second file beside the database (`-wal`), so a copy
  of the file alone can miss them. `take/2` asks SQLite for the copy instead, on
  a connection that only reads, so the app keeps writing meanwhile.
  """

  # A Postgres release does not carry the SQLite library.
  @compile {:no_warn_undefined, Exqlite.Sqlite3}

  @partial ~r/\.[0-9a-f]{8}\.partial(-journal)?\z/
  @day 86_400

  alias Exqlite.Sqlite3

  @doc """
  Writes a checked copy of `database` to `path`, in place of any file there.
  The copy has mode 600 and is one file with nothing beside it. A failure
  leaves `path` as it was. It refuses a `path` that is a database in use, the
  copied one included.
  """
  @spec take(Path.t(), Path.t()) :: :ok | {:error, String.t()}
  def take(database, path) do
    partial = partial(path)

    try do
      with :ok <- not_in_use(database, path),
           :ok <- copy(database, partial),
           :ok <- File.rename(partial, path) do
        sync(Path.dirname(path), [:directory])
      end
      |> in_words("Could not copy #{database} to #{path}")
    after
      discard(partial)
    end
  end

  # A rename over a database in use takes its name away and leaves its -wal
  # beside the new file.
  defp not_in_use(database, path) do
    cond do
      same_file?(database, path) -> {:error, "that is the database itself"}
      File.exists?(path <> "-wal") -> {:error, "that is a database in use"}
      true -> :ok
    end
  end

  defp same_file?(a, b) do
    with {:ok, a} <- File.stat(a), {:ok, b} <- File.stat(b) do
      {a.major_device, a.inode} == {b.major_device, b.inode}
    else
      _missing -> false
    end
  end

  @doc """
  A new name beside `path` to write under. Each call has its own, so two at
  once never touch each other's file.
  """
  @spec partial(Path.t()) :: Path.t()
  def partial(path) do
    unique = 4 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)
    "#{path}.#{unique}.partial"
  end

  defp copy(database, partial) do
    with :ok <- create(partial),
         {:ok, _} <- query(database, :readonly, "VACUUM INTO ?", [partial]),
         :ok <- check(partial),
         do: sync(partial, [:read, :write])
  end

  @doc """
  Makes the empty file `partial` with mode 600. SQLite writes into it as it is,
  so the data is private from the start.
  """
  @spec create(Path.t()) :: :ok | {:error, File.posix()}
  def create(partial) do
    discard_killed(Path.dirname(partial))
    with :ok <- File.write(partial, "", [:exclusive]), do: File.chmod(partial, 0o600)
  end

  @doc "Removes `partial` and the journal beside it, if they are there."
  @spec discard(Path.t()) :: :ok
  def discard(partial), do: Enum.each(["", "-journal"], &File.rm(partial <> &1))

  # What copies and imports killed over a day ago left. A younger one can still be written.
  defp discard_killed(dir) do
    with {:ok, names} <- File.ls(dir) do
      for name <- names,
          Regex.match?(@partial, name),
          file = Path.join(dir, name),
          {:ok, %{mtime: at}} <- [File.lstat(file, time: :posix)],
          at < System.os_time(:second) - @day,
          do: File.rm(file)
    end
  end

  @doc "Whether the file at `path` is a sound Ontic database."
  @spec check(Path.t()) :: :ok | {:error, String.t()}
  def check(path) do
    with {:ok, [["ok"]]} <- query(path, :readonly, "PRAGMA integrity_check"),
         {:ok, []} <- query(path, :readonly, "PRAGMA foreign_key_check"),
         {:ok, [[_]]} <- query(path, :readonly, "SELECT version FROM schema_migrations LIMIT 1") do
      :ok
    else
      {:ok, []} -> {:error, "no migration has run on it"}
      {:ok, rows} -> {:error, rows |> Enum.take(3) |> Enum.map_join("; ", &Enum.join(&1, " "))}
      error -> error
    end
    |> in_words("#{path} is not a sound Ontic database")
  end

  @doc """
  Prints the rows `sql` reads from the file at `path`, as `psql -At` does. The
  starter launcher asks with it before the release has any settings.
  """
  @spec print([charlist() | String.t()]) :: :ok
  def print([path, sql]) do
    case query(to_string(path), :readonly, to_string(sql)) do
      {:ok, rows} -> Enum.each(rows, &IO.puts(Enum.join(&1, "|")))
      {:error, reason} -> raise "cannot read #{path}: #{reason}"
    end
  end

  @doc """
  Puts a copy of the snapshot in place of `database`, which no process may have
  open. Gives the path the old database now has, or nil when there was none.

  `database` names the old file until one rename makes it name the new one, so a
  crash leaves one of the two there, whole. A link stays, and the file it names
  is the one replaced.
  """
  @spec restore(Path.t(), Path.t()) :: {:ok, Path.t() | nil} | {:error, String.t()}
  def restore(snapshot, database) do
    database = follow(database)
    partial = partial(database)
    kept = database <> Calendar.strftime(DateTime.utc_now(), ".replaced-%Y%m%dT%H%M%S")

    try do
      with :ok <- check(snapshot),
           :ok <- copy(snapshot, partial),
           {:ok, kept} <- set_aside(database, kept),
           :ok <- File.rename(partial, database),
           :ok <- sync(Path.dirname(database), [:directory]) do
        {:ok, kept}
      end
      |> in_words("Could not restore #{database}")
    after
      discard(partial)
    end
  end

  defp follow(path) do
    case File.read_link(path) do
      {:ok, target} -> Path.expand(target, Path.dirname(path))
      {:error, _not_a_link} -> path
    end
  end

  # A second name for the old file, once it holds all of its writes. SQLite
  # would read a -wal left behind as part of the new database.
  defp set_aside(database, kept) do
    if File.exists?(database) do
      with :ok <- fold_wal(database),
           :ok <- File.ln(database, kept),
           :ok <- sync(Path.dirname(database), [:directory]),
           do: {:ok, kept}
    else
      for part <- ["-wal", "-shm", "-journal"], File.exists?(database <> part) do
        File.rename!(database <> part, kept <> part)
      end

      {:ok, nil}
    end
  end

  # SQLite leaves WAL mode, and removes the files beside the database, only for
  # the one connection that has it open.
  defp fold_wal(database) do
    case query(database, :readwrite, "PRAGMA journal_mode = delete") do
      {:ok, [["delete"]]} ->
        :ok

      {:error, busy} when busy in ["Database busy", "database is locked"] ->
        {:error, "it is in use. Stop Ontic first"}

      {:error, reason} ->
        {:error,
         "the old one cannot be read (#{reason}). Move it and the files beside it away, then try again"}
    end
  end

  defp query(path, mode, sql, args \\ []) do
    with {:ok, db} <- Sqlite3.open(path, mode: mode) do
      try do
        with {:ok, statement} <- Sqlite3.prepare(db, sql) do
          try do
            :ok = Sqlite3.bind(statement, args)
            Sqlite3.fetch_all(db, statement)
          after
            Sqlite3.release(db, statement)
          end
        end
      after
        Sqlite3.close(db)
      end
    else
      _error -> {:error, "SQLite cannot open #{path}"}
    end
  end

  defp sync(path, modes) do
    with {:ok, file} <- :file.open(path, [:raw | modes]) do
      try do
        :file.sync(file)
      after
        :file.close(file)
      end
    end
  end

  defp in_words({:error, reason}, what) when is_atom(reason),
    do: {:error, "#{what}: #{:file.format_error(reason)}."}

  defp in_words({:error, reason}, what),
    do: {:error, "#{what}: #{reason |> to_string() |> String.trim_trailing(".")}."}

  defp in_words(result, _what), do: result
end
