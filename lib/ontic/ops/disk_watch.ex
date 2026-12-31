defmodule Ontic.Ops.DiskWatch do
  @moduledoc """
  Tells the owner once when a disk that Ontic or its database uses gets almost full
  (ontic.platform.low_disk).

  It reads the disks once a minute with `df`. A disk is low under a tenth of its
  size, and never above 5 GB: a tenth leaves a small disk some room, and on a large
  one a tenth is no trouble yet. It counts as well again at one and a half times
  that, so a disk that moves around the limit raises one notice and not many.

  The notice itself is the record that the owner was told. It holds across restarts
  and needs no file on the disk that is full. Once the disk is well again the notice
  gets `"over"`, and a new fall raises a new one.

  `low/0` names the disks that are low now, so this machine takes no work from a linked one
  meanwhile (`Ontic.Workers.Admission`).

  Nothing waits for this process. A reading that fails or takes too long says
  nothing, and one that breaks is tried again a minute later.
  """
  use GenServer

  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Paths, Pending, Repo}
  alias Ontic.Ops.Capacity.Readings
  alias Ontic.Pending.Item

  require Logger

  @interval to_timeout(minute: 1)
  @timeout to_timeout(second: 5)
  @most 5_000_000_000
  @actor {:system, :runtime}

  @typedoc "A disk by where it is mounted, with its sizes in bytes."
  @type disk :: %{mount: String.t(), device: String.t(), size: pos_integer(), free: integer()}

  @typedoc "What the last readings said of each disk, by its mount."
  @type seen :: %{String.t() => :low | :well}

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl GenServer
  def init(_opts) do
    Process.send_after(self(), :read, @interval)
    table = :ets.new(__MODULE__, [:named_table, read_concurrency: true])
    {:ok, %{seen: %{}, broken?: false, table: table}}
  end

  @impl GenServer
  def handle_info(:read, state) do
    {state, disks} =
      try do
        disks = disks()
        {%{state | seen: check(state.seen, disks), broken?: false}, disks}
      catch
        kind, reason ->
          # Once, since a line a minute would fill the disk further.
          state.broken? ||
            Logger.warning("Could not watch the disks: #{Exception.format_banner(kind, reason)}")

          {%{state | broken?: true}, []}
      end

    if table = state[:table], do: :ets.insert(table, {:low, low(state.seen, disks)})

    Process.send_after(self(), :read, @interval)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @doc "Where the disks are mounted that the last reading found low. It reads memory alone."
  @spec low() :: [String.t()]
  def low do
    case :ets.whereis(__MODULE__) != :undefined and :ets.lookup(__MODULE__, :low) do
      [{:low, mounts}] -> mounts
      _none -> []
    end
  end

  @doc "Which of `disks` are low by `seen`. One that this reading did not name is unknown, not low."
  @spec low(seen(), [disk()]) :: [String.t()]
  def low(seen, disks), do: for(%{mount: mount} <- disks, seen[mount] == :low, do: mount)

  @doc "Raises a notice for each of `disks` that fell low, and gives what is known of them now."
  @spec check(seen(), [disk()]) :: seen()
  def check(seen, disks) do
    Enum.reduce(disks, seen, fn disk, seen ->
      limit = limit(disk.size)

      cond do
        disk.free < limit and seen[disk.mount] != :low ->
          if told(disk.mount) == [], do: tell(disk)
          Map.put(seen, disk.mount, :low)

        disk.free >= limit * 1.5 and seen[disk.mount] != :well ->
          over(told(disk.mount))
          Map.put(seen, disk.mount, :well)

        true ->
          seen
      end
    end)
  end

  @doc "The free space under which a disk of `size` bytes is low: a tenth of it, at most 5 GB."
  @spec limit(pos_integer()) :: number()
  def limit(size), do: min(size / 10, @most)

  @doc """
  The disks in the text of `df -Pk`, each once. Volumes of one macOS container share
  their space, so they are one disk. Memory shown as a disk is none.
  """
  @spec parse(String.t()) :: [disk()]
  def parse(text) do
    for [device, size, free, mount] <-
          Regex.scan(~r/^(\S.*?)\s+(\d+)\s+\d+\s+(-?\d+)\s+\d+%\s+(\/.*)$/m, text,
            capture: :all_but_first
          ),
        size != "0",
        device != "tmpfs" do
      %{
        mount: mount,
        device: Regex.replace(~r/^(\/dev\/disk\d+)s.*/, device, "\\1"),
        size: String.to_integer(size) * 1024,
        free: String.to_integer(free) * 1024
      }
    end
    |> Enum.uniq_by(& &1.device)
  end

  # Two commands, so a worktree on a volume that hangs hides no other disk.
  defp disks do
    Enum.uniq_by(df([Paths.state_dir() | database()]) ++ df(Readings.roots()), & &1.device)
  end

  defp df([]), do: []
  defp df(paths), do: paths |> Readings.df(@timeout) |> parse()

  if Application.compile_env(:ontic, :db, :postgres) == :sqlite do
    defp database, do: [Path.dirname(Repo.config()[:database])]
  else
    # Postgres tells its folder only to some roles, and here no row says that it does
    # not. Linux packages keep it, or a link to it, in one place.
    defp database do
      config = Repo.config()
      host = config[:socket_dir] || config[:hostname] || "localhost"

      if String.starts_with?(host, "/") or host in ["localhost", "127.0.0.1", "::1"] do
        named = from s in "pg_settings", where: s.name == "data_directory", select: s.setting

        case Repo.all(named, log: false) do
          [folder] -> [folder]
          [] -> Enum.filter(["/var/lib/postgresql"], &File.dir?/1)
        end
      else
        []
      end
    end
  end

  # The notices of a fall that is not over.
  defp told(mount) do
    Repo.all(
      from i in Item,
        where:
          i.kind == :report and i.refs["about"] == "low_disk" and i.refs["disk"] == ^mount and
            is_nil(i.refs["over"])
    )
  end

  defp tell(disk) do
    {:ok, _} =
      Ledger.transact(@actor, "A disk is almost full", fn _change ->
        {:ok,
         Pending.open!(@actor, %{
           kind: :report,
           summary:
             "The disk at #{disk.mount} is almost full: #{gb(disk.free)} of #{gb(disk.size)} free. " <>
               "Ontic or its database can stop when it is full.",
           refs: %{"about" => "low_disk", "disk" => disk.mount, "free" => disk.free}
         })}
      end)
  end

  defp over([]), do: :ok

  defp over(items) do
    {:ok, _} =
      Ledger.transact(@actor, "A disk has room again", fn _change ->
        for item <- items do
          item |> Ecto.Changeset.change(refs: Map.put(item.refs, "over", true)) |> Repo.update!()
        end

        {:ok, length(items)}
      end)
  end

  defp gb(bytes) when bytes < 10_000_000_000,
    do: "#{:erlang.float_to_binary(max(bytes, 0) / 1.0e9, decimals: 1)} GB"

  defp gb(bytes), do: "#{round(bytes / 1.0e9)} GB"
end
