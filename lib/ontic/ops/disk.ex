defmodule Ontic.Ops.Disk do
  @timeout 5_000

  @moduledoc """
  Reads of host paths that never stall the VM
  (ontic.platform.reads_never_stall).

  Every `File` call waits its turn at the VM's one file server, so a read
  that never returns holds every File call queued behind it: page loads,
  /healthz and the backfill with them. On the host macOS can hold a read that
  way. A LaunchAgent with no access reading a folder macOS guards
  (Documents, Downloads, Desktop, iCloud Drive) can wait on a prompt nobody
  sees, and a read of an iCloud file that is not downloaded waits for the
  download. The vault sits in Documents, which syncs to iCloud, and an
  archive import reads Downloads.

  The readers that can reach those paths read here instead: raw, past the
  file server, each read in a task under `Ontic.Ops.Disk.Tasks` that no
  caller is linked to. A read with no answer within its deadline (option
  `:timeout`, #{@timeout} ms by default) answers `{:error, {:stalled, ms}}`,
  which `format_error/1` puts in words a page can show, and logs one
  warning with the path and where the read is stuck.

  Readers take turns, each a dirty I/O thread: at most half the VM's dirty
  I/O threads read here at once, stuck readers included, and a read past
  that waits for a turn within its deadline. Fast metadata has two reserved
  turns on the host, with bulk reads using the remaining three. The other
  dirty I/O threads stay available for the rest of the VM.

  A reader past its deadline is left to finish, not killed. It sits in a
  system call on one of those threads, and a kill frees neither; alive, it
  keeps its turn and tells this module when the thread is free again. Until
  then a read in the stuck read's folder, or below it, answers stalled at
  once, and while stuck reads hold every turn, every read here does.
  """
  use GenServer

  alias Ontic.Ops.Health

  require Logger

  @tasks Ontic.Ops.Disk.Tasks
  @stuck __MODULE__
  @max_files 5_000
  @max_depth 12

  @type error :: File.posix() | :too_large | {:stalled, pos_integer()} | :unavailable

  @doc "Starts the process that hands out turns and owns the table of stuck reads."
  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The bytes of the file at `path`."
  @spec read(Path.t(), keyword()) :: {:ok, binary()} | {:error, error()}
  def read(path, opts \\ []),
    do: run(path, {:entry, Path.dirname(path)}, fn -> :prim_file.read_file(path) end, opts)

  @doc "Reads at most one byte past the limit to tell oversized files from files at the limit."
  @spec read_bounded(Path.t(), non_neg_integer(), keyword()) ::
          {:ok, binary()} | {:error, error()}
  def read_bounded(path, limit, opts \\ []) when is_integer(limit) and limit >= 0 do
    run(path, {:entry, Path.dirname(path)}, fn -> bounded_read(path, limit) end, opts)
  end

  defp bounded_read(path, limit) do
    case raw_head(path, limit + 1) do
      {:ok, bytes} when byte_size(bytes) > limit -> {:error, :too_large}
      result -> result
    end
  end

  @doc "The first `length` bytes of the file at `path`, or all of a shorter one."
  @spec head(Path.t(), pos_integer(), keyword()) :: {:ok, binary()} | {:error, error()}
  def head(path, length, opts \\ []) when is_integer(length) and length > 0 do
    run(path, {:entry, Path.dirname(path)}, fn -> raw_head(path, length) end, opts)
  end

  @doc "The last `length` bytes of the file at `path`, or all of a shorter one."
  @spec tail(Path.t(), pos_integer(), keyword()) :: {:ok, binary()} | {:error, error()}
  def tail(path, length, opts \\ []) when is_integer(length) and length > 0 do
    run(path, {:entry, Path.dirname(path)}, fn -> raw_tail(path, length) end, opts)
  end

  defp raw_tail(path, length) do
    with {:ok, file} <- :prim_file.open(path, [:read, :raw, :binary]) do
      try do
        with {:ok, size} <- :prim_file.position(file, :eof),
             {:ok, _start} <- :prim_file.position(file, max(size - length, 0)) do
          case :prim_file.read(file, length) do
            :eof -> {:ok, <<>>}
            result -> result
          end
        end
      after
        :prim_file.close(file)
      end
    end
  end

  defp raw_head(path, length) do
    with {:ok, file} <- :prim_file.open(path, [:read, :raw, :binary]) do
      try do
        case :prim_file.read(file, length) do
          :eof -> {:ok, <<>>}
          result -> result
        end
      after
        :prim_file.close(file)
      end
    end
  end

  @doc """
  Moves the file `from` to `to`, replacing a file or a symlink there. A rename
  is instant whatever the size. Across volumes it copies first, and a copy that
  fails, as on a full disk, leaves nothing at `to`.
  """
  @spec move(Path.t(), Path.t()) :: :ok | {:error, File.posix()}
  def move(from, to) do
    with {:error, :exdev} <- File.rename(from, to), do: copy_over(from, to)
  end

  @doc false
  def copy_over(from, to) do
    partial = to <> "." <> Ecto.UUID.generate()

    try do
      with :ok <- File.cp(from, partial), :ok <- File.rename(partial, to), do: File.rm(from)
    after
      File.rm(partial)
    end
  end

  @doc "The stat of `path`, symlinks followed, times in POSIX seconds."
  @spec stat(Path.t(), keyword()) :: {:ok, File.Stat.t()} | {:error, error()}
  def stat(path, opts \\ []),
    do: run(path, {:entry, Path.dirname(path)}, fn -> raw_stat(path) end, opts, :fast)

  @doc "The stat of the entry itself, without following its symlink."
  @spec lstat(Path.t(), keyword()) :: {:ok, File.Stat.t()} | {:error, error()}
  def lstat(path, opts \\ []) do
    run(
      path,
      {:entry, Path.dirname(path)},
      fn -> raw_lstat(path) end,
      opts,
      :fast
    )
  end

  @doc "The names in the directory `dir`."
  @spec ls(Path.t(), keyword()) :: {:ok, [String.t()]} | {:error, error()}
  def ls(dir, opts \\ []) do
    run(
      dir,
      {:entry, dir},
      fn ->
        with {:ok, names} <- :prim_file.list_dir(dir),
             do: {:ok, Enum.map(names, &IO.chardata_to_string/1)}
      end,
      opts
    )
  end

  @doc "Where the symlink at `path` points, or `{:error, :einval}` when it is none."
  @spec read_link(Path.t(), keyword()) :: {:ok, Path.t()} | {:error, error()}
  def read_link(path, opts \\ []) do
    run(path, {:entry, Path.dirname(path)}, fn -> raw_read_link(path) end, opts, :fast)
  end

  @doc """
  Follows symlinks in an absolute path, including the existing prefix of a missing path.
  A caller can supply a raw link reader with `:read_link` to simulate a stalled lookup.
  """
  @spec realpath(Path.t(), keyword()) :: {:ok, Path.t()} | {:error, error()}
  def realpath(path, opts \\ []) do
    [_root | parts] = Path.split(path)
    timeout = Keyword.get(opts, :timeout, @timeout)
    read_link = Keyword.get(opts, :read_link, &raw_read_link/1)

    run(path, {:path, path}, fn -> resolve(parts, "/", 0, timeout, read_link) end, opts, :fast)
  end

  @doc "Resolve links inside a catalog task that already owns its own read deadline."
  def raw_realpath("/" <> _ = path) do
    [_root | parts] = Path.split(path)
    resolve(parts, "/", 0, nil, &raw_read_link/1)
  end

  defp resolve([], acc, _hops, _timeout, _read_link), do: {:ok, acc}

  defp resolve(["." | rest], acc, hops, timeout, read_link),
    do: resolve(rest, acc, hops, timeout, read_link)

  defp resolve([".." | rest], acc, hops, timeout, read_link),
    do: resolve(rest, Path.dirname(acc), hops, timeout, read_link)

  defp resolve([part | rest], acc, hops, timeout, read_link) do
    next = Path.join(acc, part)

    if timeout && stuck_at?({:path, next}) do
      {:error, {:stalled, timeout}}
    else
      if timeout do
        Process.put({__MODULE__, :area}, if(acc == "/", do: {:path, next}, else: {:entry, acc}))
      end

      case read_link.(next) do
        {:ok, target} when hops < 40 ->
          [_root | target_parts] = target |> Path.expand(acc) |> Path.split()
          resolve(target_parts ++ rest, "/", hops + 1, timeout, read_link)

        _not_a_link ->
          resolve(rest, next, hops, timeout, read_link)
      end
    end
  end

  defp raw_read_link(path) do
    with {:ok, target} <- :prim_file.read_link(path), do: {:ok, IO.chardata_to_string(target)}
  end

  @doc """
  Up to #{@max_files} regular files at or under `path`, each with its stat,
  in name order. Entries more than #{@max_depth} levels below `path` are skipped.
  Names that start with a dot are left out, as `Path.wildcard/1` leaves
  them out. A symlink below `path` counts when it points at a regular file,
  and a symlinked directory is not entered, so a link loop ends.

  When `path` itself cannot be stat'ed or listed (missing, or a folder
  macOS or its mode keeps Ontic out of) the walk answers that error, so a
  refused folder never reads as an empty one. A file or folder below
  `path` that cannot be read is left out, so one locked subfolder does not
  fail the whole tree.
  """
  @spec files(Path.t(), keyword()) :: {:ok, [{Path.t(), File.Stat.t()}]} | {:error, error()}
  def files(path, opts \\ []) do
    run(
      path,
      {:tree, path},
      fn ->
        with {:ok, stat} <- raw_stat(path),
             {:ok, {files, _left}} <- walk(path, stat, 0, {[], @max_files}) do
          {:ok, Enum.reverse(files)}
        end
      end,
      opts
    )
  end

  @doc """
  The reads past their deadline that have not finished, oldest first.
  """
  @spec stuck() :: [%{pid: pid(), path: Path.t(), since: integer()}]
  def stuck do
    stuck_entries()
    |> Enum.map(fn {pid, path, _area, since, _lane} -> %{pid: pid, path: path, since: since} end)
    |> Enum.sort_by(& &1.since)
  end

  @doc ~S'Words for a read error, to follow "Could not read <name>: ".'
  @spec format_error(
          error()
          | :malformed_loose_ref
          | :malformed_packed_refs
          | :symlink
          | :non_regular
        ) :: String.t()
  def format_error({:stalled, ms}) do
    "no answer within #{duration(ms)}. macOS may be keeping Ontic out of that folder, " <>
      "or the file is still downloading from iCloud"
  end

  def format_error(reason) when reason in [:eacces, :eperm] do
    "permission denied. macOS may be keeping Ontic out of that folder " <>
      "(Full Disk Access or Files and Folders in System Settings)"
  end

  def format_error(:malformed_loose_ref), do: "malformed Git branch reference"
  def format_error(:malformed_packed_refs), do: "malformed Git packed references"
  def format_error(:symlink), do: "symbolic link is not allowed"
  def format_error(:non_regular), do: "not a regular file"
  def format_error(:too_large), do: "the file is too large"
  def format_error(:unavailable), do: "disk reader is shutting down"
  def format_error(reason), do: reason |> :file.format_error() |> to_string()

  # A no-break space, so the number never ends a line without its unit.
  defp duration(ms) when rem(ms, 1_000) == 0, do: "#{div(ms, 1_000)}\u00A0s"
  defp duration(ms), do: "#{ms}\u00A0ms"

  defp run(path, area, read, opts, lane \\ :bulk) do
    timeout = Keyword.get(opts, :timeout, @timeout)
    deadline = now() + timeout

    cond do
      not available?() ->
        {:error, :unavailable}

      stuck_at?(area) or lane_stuck?(lane) ->
        {:error, {:stalled, timeout}}

      true ->
        run_task(path, area, read, timeout, deadline, lane)
    end
  end

  defp available? do
    Process.whereis(__MODULE__) != nil and Process.whereis(@tasks) != nil and
      :ets.whereis(@stuck) != :undefined
  end

  defp run_task(path, area, read, timeout, deadline, lane) do
    task =
      try do
        Task.Supervisor.async_nolink(@tasks, fn -> in_turn(read, deadline, lane) end)
      catch
        :exit, reason when reason in [:noproc, :normal, :shutdown] ->
          nil

        :exit, {reason, _}
        when reason in [:noproc, :normal, :shutdown] or
               (is_tuple(reason) and elem(reason, 0) == :shutdown) ->
          nil
      end

    case task do
      nil ->
        {:error, :unavailable}

      task ->
        case Task.yield(task, timeout) || overdue(task, path, area) do
          {:ok, :unavailable} -> {:error, :unavailable}
          {:ok, :late} -> waited(path, timeout, lane)
          {:ok, result} -> result
          {:exit, :shutdown} -> {:error, :unavailable}
          {:exit, {:shutdown, _}} -> {:error, :unavailable}
          {:exit, reason} -> exit(reason)
          :stuck -> left_running(task.pid, path, timeout)
        end
    end
  end

  # The reader waits for a turn, and gives up without reading once its
  # caller's deadline has passed.
  defp in_turn(read, deadline, lane) do
    case GenServer.call(__MODULE__, {:turn, deadline, lane}, :infinity) do
      :go -> read.()
      :late -> :late
    end
  catch
    :exit, {reason, {GenServer, :call, [__MODULE__ | _]}}
    when reason in [:noproc, :normal, :shutdown] or
           (is_tuple(reason) and elem(reason, 0) == :shutdown) ->
      :unavailable
  end

  # Past the deadline a reader that holds a turn is stuck in its read. One
  # still waiting for a turn is told it is late, so it ends without reading.
  defp overdue(task, path, area) do
    case GenServer.call(__MODULE__, {:overdue, task.pid, path, area}) do
      :reading -> Task.ignore(task) || :stuck
      :waiting -> Task.yield(task, :infinity)
    end
  catch
    :exit, {reason, {GenServer, :call, [__MODULE__ | _]}}
    when reason in [:noproc, :normal, :shutdown] or
           (is_tuple(reason) and elem(reason, 0) == :shutdown) ->
      Task.ignore(task)
      {:ok, :unavailable}
  end

  # A read touches one entry of a folder; a walk touches a whole tree, so a
  # stuck read anywhere in it, or above it, stops it.
  defp stuck_at?({kind, path}) do
    Enum.any?(stuck_entries(), fn {_pid, _path, {_kind, area}, _since, _lane} ->
      inside?(path, area) or (kind == :tree and inside?(area, path))
    end)
  end

  defp lane_stuck?(lane) do
    stuck = stuck_entries()
    length(stuck) >= cap() or Enum.count(stuck, &(elem(&1, 4) == lane)) >= lane_cap(lane)
  end

  # During supervision shutdown Ontic.Ops.Disk terminates before Oban, deleting
  # the ETS table while in-flight SourceRefresh jobs may still call Disk.
  defp stuck_entries do
    case :ets.whereis(@stuck) do
      :undefined ->
        []

      _tid ->
        try do
          :ets.tab2list(@stuck)
        rescue
          ArgumentError -> []
        end
    end
  end

  defp inside?(path, dir),
    do: path == dir or String.starts_with?(path, String.trim_trailing(dir, "/") <> "/")

  defp cap, do: max(div(:erlang.system_info(:dirty_io_schedulers), 2), 1)

  defp lane_cap(:fast), do: min(2, cap())
  defp lane_cap(:bulk), do: max(cap() - 2, 1)

  defp now, do: System.monotonic_time(:millisecond)

  defp waited(path, timeout, lane) do
    Logger.warning(
      "Ontic.Ops.Disk: reading #{path} found no free turn within #{timeout} ms; " <>
        "all #{lane_cap(lane)} #{lane} turns are in use"
    )

    {:error, {:stalled, timeout}}
  end

  defp left_running(pid, path, timeout) do
    Logger.warning(
      "Ontic.Ops.Disk: reading #{path} had no answer within #{timeout} ms; " <>
        "leaving it to finish at #{Health.where(pid)}"
    )

    {:error, {:stalled, timeout}}
  end

  defp raw_stat(path) do
    with {:ok, info} <- :prim_file.read_file_info(path, [{:time, :posix}]),
         do: {:ok, File.Stat.from_record(info)}
  end

  defp raw_lstat(path) do
    with {:ok, info} <- :prim_file.read_link_info(path, [{:time, :posix}]),
         do: {:ok, File.Stat.from_record(info)}
  end

  defp walk(path, %File.Stat{type: :regular} = stat, _depth, {files, left}),
    do: {:ok, {[{path, stat} | files], left - 1}}

  defp walk(path, %File.Stat{type: :directory}, depth, acc) when depth < @max_depth do
    with {:ok, names} <- :prim_file.list_dir(path) do
      found =
        names
        |> Enum.map(&IO.chardata_to_string/1)
        |> Enum.reject(&String.starts_with?(&1, "."))
        |> Enum.sort()
        |> Enum.reduce_while(acc, fn name, {_, left} = acc ->
          if left == 0,
            do: {:halt, acc},
            else: {:cont, entry(Path.join(path, name), depth + 1, acc)}
        end)

      {:ok, found}
    end
  end

  defp walk(_path, _stat, _depth, acc), do: {:ok, acc}

  defp entry(path, depth, acc) do
    case raw_lstat(path) do
      {:ok, %File.Stat{type: :symlink}} ->
        case raw_stat(path) do
          {:ok, %File.Stat{type: :regular} = stat} ->
            {:ok, found} = walk(path, stat, depth, acc)
            found

          _other ->
            acc
        end

      {:ok, stat} ->
        case walk(path, stat, depth, acc) do
          {:ok, found} -> found
          {:error, _reason} -> acc
        end

      {:error, _reason} ->
        acc
    end
  end

  @impl GenServer
  def init(nil) do
    :ets.new(@stuck, [:named_table, :protected, :set])
    {:ok, %{reading: %{}, waiting: %{fast: :queue.new(), bulk: :queue.new()}}}
  end

  @impl GenServer
  def handle_call({:turn, deadline, lane}, {pid, _tag} = from, state) do
    cond do
      now() >= deadline ->
        {:reply, :late, state}

      free?(state, lane) ->
        {:reply, :go, take_turn(state, pid, lane)}

      true ->
        {:noreply, update_in(state.waiting[lane], &:queue.in({pid, deadline, from}, &1))}
    end
  end

  def handle_call({:overdue, pid, path, area}, _from, state) do
    case Map.fetch(state.reading, pid) do
      {:ok, lane} ->
        area =
          case Process.info(pid, {:dictionary, {__MODULE__, :area}}) do
            {{:dictionary, _key}, {kind, _} = current} when kind in [:entry, :path] -> current
            _ -> area
          end

        :ets.insert(@stuck, {pid, path, area, now(), lane})
        {:reply, :reading, state}

      :error ->
        waiting =
          Map.new(state.waiting, fn {lane, queue} ->
            {late, waiting} =
              queue |> :queue.to_list() |> Enum.split_with(&match?({^pid, _, _}, &1))

            for {_pid, _deadline, from} <- late, do: GenServer.reply(from, :late)
            {lane, :queue.from_list(waiting)}
          end)

        {:reply, :waiting, %{state | waiting: waiting}}
    end
  end

  @impl GenServer
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    case :ets.take(@stuck, pid) do
      [{^pid, path, _area, since, _lane}] ->
        Logger.info(
          "Ontic.Ops.Disk: reading #{path} finished #{now() - since} ms past its deadline"
        )

      [] ->
        :ok
    end

    state = %{state | reading: Map.delete(state.reading, pid)}
    {:noreply, state |> next_turn(:fast) |> next_turn(:bulk)}
  end

  defp free?(state, lane) do
    map_size(state.reading) < cap() and
      Enum.count(state.reading, fn {_pid, active} -> active == lane end) < lane_cap(lane)
  end

  defp take_turn(state, pid, lane) do
    Process.monitor(pid)
    put_in(state.reading[pid], lane)
  end

  defp next_turn(state, lane) do
    with true <- free?(state, lane),
         {{:value, {pid, deadline, from}}, waiting} <- :queue.out(state.waiting[lane]) do
      state = put_in(state.waiting[lane], waiting)

      if now() < deadline do
        GenServer.reply(from, :go)
        next_turn(take_turn(state, pid, lane), lane)
      else
        GenServer.reply(from, :late)
        next_turn(state, lane)
      end
    else
      _full_or_empty -> state
    end
  end
end
