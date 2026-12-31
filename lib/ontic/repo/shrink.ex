defmodule Ontic.Repo.Shrink do
  @moduledoc """
  Gives the space that deleted rows left in the database file of a SQLite build back to the
  disk (ontic.platform.sqlite_shrink). SQLite keeps that space for new rows, so the file never
  gets smaller by itself. Postgres needs none of this.

  `VACUUM` writes the whole file anew. Pages go on reading meanwhile, but each write waits, and
  `Ontic.Repo.Pool` refuses one that waited a minute. So it runs at night while no agent works,
  only when enough of the file is free, and ends itself after 55 seconds. SQLite then leaves the
  file as it was. On a machine with other work a file of 1 GB took 11 seconds and one of 2 GB took
  25.
  """
  alias Ontic.Ops.Capacity.Readings
  alias Ontic.Ops.Quiet
  alias Ontic.Updates.Wish

  require Logger

  # Below a quarter new rows fill the space soon enough.
  @share 0.25
  @days 7
  @longest to_timeout(second: 55)
  # Seconds.
  @till_next_night 12 * 3600
  @after_start to_timeout(hour: 1)

  @type skipped :: :little_free | :lately | :busy | :disk
  @type sizes :: %{before: pos_integer(), now: pos_integer()}

  @doc """
  Shrinks the file of `repo`, unless something speaks against it now. Options, for tests:
  `:quiet?` and `:disk_free` are functions, `:stamp` is the file that says when it last ran, and
  `:longest` is how many milliseconds it may take.
  """
  @spec run(module(), keyword()) :: {:ok, sizes()} | {:skipped, skipped()} | {:error, String.t()}
  def run(repo \\ Ontic.Repo, opts \\ []) do
    %{size: size, free: free} = pages(repo)
    stamp = Keyword.get_lazy(opts, :stamp, &stamp/0)

    cond do
      free < size * @share -> {:skipped, :little_free}
      lately?(stamp) -> {:skipped, :lately}
      not Keyword.get(opts, :quiet?, &quiet?/0).() -> {:skipped, :busy}
      not room?(repo, size, opts) -> {:skipped, :disk}
      true -> shrink(repo, size, stamp, opts)
    end
  end

  # One that failed is tried again the next night, and not in this one.
  defp shrink(repo, size, stamp, opts) do
    File.write!(stamp, "")
    until = System.monotonic_time(:millisecond) + Keyword.get(opts, :longest, @longest)

    case write(repo, "VACUUM", deadline: until) do
      {:ok, _done} ->
        # The new file lies in the -wal until its pages move over.
        write(repo, "PRAGMA wal_checkpoint(TRUNCATE)", [])
        sizes = %{before: size, now: pages(repo).size}
        Logger.info("The database file went from #{mb(sizes.before)} to #{mb(sizes.now)} MB.")
        {:ok, sizes}

      {:error, error} ->
        File.touch!(stamp, System.os_time(:second) - (@days * 86_400 - @till_next_night))
        {:error, "#{mb(size)} MB, #{Exception.message(error)}"}
    end
  end

  defp write(repo, sql, opts), do: repo.query(sql, [], [write: true, timeout: :infinity] ++ opts)

  @doc "The size of the database file of `repo`, in bytes."
  @spec size(module()) :: pos_integer()
  def size(repo), do: pages(repo).size

  defp pages(repo) do
    [size, pages, free] =
      for name <- ~w(page_size page_count freelist_count) do
        %{rows: [[n]]} = repo.query!("PRAGMA #{name}")
        n
      end

    %{size: size * pages, free: size * free}
  end

  defp lately?(stamp) do
    case File.stat(stamp, time: :posix) do
      {:ok, %{mtime: at}} -> System.os_time(:second) - at < @days * 86_400
      {:error, _none} -> false
    end
  end

  @doc """
  Whether no agent works, no update is under way and none restarted Ontic in the last hour.
  """
  @spec quiet?() :: boolean()
  def quiet? do
    {up, _since} = :erlang.statistics(:wall_clock)

    up >= @after_start and not Quiet.draining?() and Wish.open() == nil and Quiet.report().quiet
  end

  # It writes the new file twice: in the folder for temporary files and beside the old one.
  defp room?(repo, size, opts) do
    free = Keyword.get(opts, :disk_free, &disk_free/1)
    at_least = free.(folders(repo))
    at_least != nil and at_least >= 2 * size
  end

  @doc "The folders that a `VACUUM` of `repo` writes to."
  @spec folders(module()) :: [Path.t()]
  def folders(repo) do
    %{rows: [[_number, "main", file] | _]} = repo.query!("PRAGMA database_list")
    [Path.dirname(file), temporary()]
  end

  @doc "The free space of the fullest disk among those of `paths`, in bytes, or nil when unknown."
  @spec disk_free([Path.t()]) :: non_neg_integer() | nil
  def disk_free(paths), do: paths |> Readings.df(to_timeout(second: 10)) |> Readings.parse_df()

  # Where SQLite looks first.
  defp temporary,
    do: System.get_env("SQLITE_TMPDIR") || System.get_env("TMPDIR") || "/var/tmp"

  defp stamp, do: Path.join(Ontic.Paths.state_dir(), "database-shrunk")

  defp mb(bytes), do: div(bytes, 1_000_000)
end
