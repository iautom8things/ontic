defmodule Ontic.Ops.Capacity.Readings do
  @moduledoc """
  Reads this machine's processor, memory and disk for `Ontic.Ops.Capacity`.
  Linux answers from `/proc` and `/sys` with no command. macOS answers from
  `sysctl` and, for the CPU, `Ontic.Ops.Capacity.CpuSup`. A file or a name that is
  missing, as in some containers, makes its own value unknown and no other.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Bw, Paths, Repo}
  alias Ontic.Fleet.Store
  alias Ontic.Ops.{Capacity, Cmd, Disk}
  alias Ontic.Ops.Capacity.{Speed, Weight}
  alias Ontic.Workers.{Tickets, Worker}

  @timeout to_timeout(second: 1)
  @most_roots 8
  @slow_share 0.5

  @doc "The functions `Ontic.Ops.Capacity` reads with, by what each reads."
  @spec all() :: %{atom() => (-> term())}
  def all do
    %{
      linked?: &linked?/0,
      now: fn -> System.monotonic_time(:millisecond) end,
      kinds: fn -> kinds(:os.type()) end,
      ticks: fn -> ticks(:os.type()) end,
      memory: fn -> memory(:os.type()) end,
      disk: &disk/0,
      weight: &Weight.saved/0,
      known_speed: &Speed.known/0,
      speed: &Speed.test/0
    }
  end

  # A machine that only reads this one has a key here and no entry in peers.json.
  defp linked? do
    Enum.any?(Store.list(), & &1.enabled) or
      case Disk.ls(Path.join(Paths.config_dir(), "peers"), timeout: @timeout) do
        {:ok, names} -> Enum.any?(names, &String.ends_with?(&1, ".key"))
        _none -> false
      end
  end

  ## The processor

  defp kinds({:unix, :linux}) do
    for n <- cpus() do
      with {:ok, text} <- file("/sys/devices/system/cpu/cpu#{n}/cpu_capacity"),
           {capacity, _rest} <- Integer.parse(text),
           do: capacity,
           else: (_missing -> nil)
    end
    |> by_capacity()
  end

  defp kinds({:unix, :darwin}) do
    levels = for n <- 0..3, do: "hw.perflevel#{n}.logicalcpu"
    by_level(sysctl(["hw.optional.arm64" | levels]), length(cpus()))
  end

  defp kinds(_other), do: %{cores: length(cpus())}

  defp cpus, do: Enum.to_list(0..(:erlang.system_info(:logical_processors_online) - 1)//1)

  @doc """
  The cores by what Linux says each can do, in the order of their numbers. The
  most able ones are the fast ones, and a slow one's share is what it can do beside
  them. With one missing, the kinds are unknown and all count the same.
  """
  @spec by_capacity([pos_integer() | nil]) :: map()
  def by_capacity(capacities) do
    cores = length(capacities)

    if cores > 0 and Enum.all?(capacities, &(is_integer(&1) and &1 > 0)) do
      most = Enum.max(capacities)
      fast = Enum.count(capacities, &(&1 == most))

      %{
        cores: cores,
        fast_cores: fast,
        slow_cores: cores - fast,
        shares: Enum.map(capacities, &(&1 / most))
      }
    else
      %{cores: cores}
    end
  end

  @doc """
  The cores by the levels macOS names, level 0 being the fast ones. It does not
  say what a slower core can do, so one counts as half a fast one. Apple's chips
  number the slowest cores first. On any other chip the kinds are unknown.
  """
  @spec by_level(map(), pos_integer()) :: map()
  def by_level(values, cores) do
    levels = for n <- 0..3, count = values["hw.perflevel#{n}.logicalcpu"], count > 0, do: count

    with 1 <- values["hw.optional.arm64"],
         [fast | slower] <- levels,
         true <- fast + Enum.sum(slower) == cores do
      slow = cores - fast
      shares = List.duplicate(@slow_share, slow) ++ List.duplicate(1.0, fast)
      %{cores: cores, fast_cores: fast, slow_cores: slow, shares: shares}
    else
      _unknown -> %{cores: cores}
    end
  end

  # In a container with a CPU limit the counts are the host's, not what is ours.
  defp ticks({:unix, :linux}) do
    if limited?(), do: nil, else: with({:ok, text} <- file("/proc/stat"), do: parse_stat(text))
  end

  defp ticks({:unix, :darwin}), do: Capacity.CpuSup.ticks()
  defp ticks(_other), do: nil

  defp limited? do
    case file("/sys/fs/cgroup/cpu.max") do
      {:ok, "max" <> _} -> false
      {:ok, _quota} -> true
      _missing -> false
    end
  end

  @doc "Each core's {busy, all} ticks since boot in the text of `/proc/stat`, or nil."
  @spec parse_stat(String.t()) :: [{non_neg_integer(), pos_integer()}] | nil
  def parse_stat(text) do
    cores =
      for "cpu" <> <<digit, _::binary>> = line <- String.split(text, "\n"), digit in ?0..?9 do
        [_name | ticks] = String.split(line)
        # Guest time stands in user time already.
        ticks = ticks |> Enum.take(8) |> Enum.map(&String.to_integer/1)
        all = Enum.sum(ticks)
        {all - Enum.at(ticks, 3, 0) - Enum.at(ticks, 4, 0), all}
      end

    if cores != [], do: cores
  end

  @doc "A digest that changes with the hardware and never with an update."
  @spec hardware() :: String.t()
  def hardware do
    memory = memory(:os.type())[:memory_total]

    [
      :erlang.system_info(:system_architecture),
      length(cpus()),
      memory && round(memory / 2 ** 30),
      model(:os.type())
    ]
    |> inspect()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp model({:unix, :linux}) do
    with {:ok, text} <- file("/proc/cpuinfo") do
      text
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, ["model name", "CPU implementer", "CPU part"]))
      |> Enum.uniq()
    end
  end

  defp model({:unix, :darwin}), do: sysctl_text(["machdep.cpu.brand_string", "hw.model"])
  defp model(_other), do: nil

  ## Memory

  defp memory({:unix, :linux}) do
    limit = with {:ok, text} <- file("/sys/fs/cgroup/memory.max"), do: bytes(text)
    used = with {:ok, text} <- file("/sys/fs/cgroup/memory.current"), do: bytes(text)
    stall = with {:ok, text} <- file("/proc/pressure/memory"), do: parse_pressure(text)
    info = with {:ok, text} <- file("/proc/meminfo"), do: parse_meminfo(text)

    if(is_map(info), do: info, else: %{})
    |> within(limit, used)
    |> Map.put(:memory_stall, if(is_float(stall), do: stall))
  end

  defp memory({:unix, :darwin}) do
    ["hw.memsize", "kern.memorystatus_level", "kern.memorystatus_vm_pressure_level"]
    |> sysctl()
    |> mac_memory()
  end

  defp memory(_other), do: %{}

  @doc "The memory in the values `sysctl` has for it on macOS, which says what percent is free."
  @spec mac_memory(map()) :: map()
  def mac_memory(values) do
    total = values["hw.memsize"]
    percent = values["kern.memorystatus_level"]

    %{
      memory_total: total,
      memory_free: if(total && percent in 0..100, do: div(total * percent, 100)),
      memory_level:
        case values["kern.memorystatus_vm_pressure_level"] do
          1 -> :normal
          2 -> :warning
          4 -> :critical
          _unknown -> nil
        end
    }
  end

  @doc "The total and the available memory in the text of `/proc/meminfo`, in bytes."
  @spec parse_meminfo(String.t()) :: map()
  def parse_meminfo(text) do
    sizes =
      for [_line, name, kb] <- Regex.scan(~r/^(MemTotal|MemAvailable):\s+(\d+) kB$/m, text),
          into: %{},
          do: {name, String.to_integer(kb) * 1024}

    %{memory_total: sizes["MemTotal"], memory_free: sizes["MemAvailable"]}
  end

  @doc "`memory` inside a container's own limit, with what it uses."
  @spec within(map(), term(), term()) :: map()
  def within(%{memory_total: total, memory_free: free} = memory, limit, used)
      when is_integer(total) and is_integer(free) and is_integer(limit) and limit < total do
    left = if is_integer(used), do: max(limit - used, 0), else: limit
    %{memory | memory_total: limit, memory_free: min(free, left)}
  end

  def within(memory, _limit, _used), do: memory

  @doc "The percent of the last minute some task waited for memory, in `/proc/pressure/memory`."
  @spec parse_pressure(String.t()) :: float() | nil
  def parse_pressure(text) do
    with [_all, percent] <- Regex.run(~r/^some .*\bavg60=(\d+\.\d+)/m, text),
         do: String.to_float(percent)
  end

  ## The disk

  @doc "Where worktrees land: beside the newest worker's, and in the boards' roots."
  @spec roots() :: [Path.t()]
  def roots do
    newest =
      Repo.one(
        from w in Worker,
          where: not is_nil(w.worktree) and is_nil(w.worktree_removed_at),
          order_by: [desc: w.updated_at],
          limit: 1,
          select: w.worktree
      )

    roots = List.wrap(newest) ++ Enum.map(Bw.boards(), &Tickets.locate(&1).root)

    Enum.take(Enum.uniq(roots), @most_roots)
  end

  defp disk do
    case roots() do
      [] ->
        nil

      roots ->
        roots |> df(@timeout) |> parse_df()
    end
  end

  @doc """
  What `df -Pk` prints for the disks of `paths`. For one that is gone, such as a
  deleted worktree, it asks for the nearest folder above it, which was on the same disk.
  Only `df` looks at the paths, so a volume that hangs holds no thread of the VM.
  """
  @spec df([Path.t()], pos_integer()) :: String.t()
  def df(paths, timeout) do
    case Cmd.run_leaf("df", ["-Pk" | paths], timeout: timeout, stderr_to_stdout: true) do
      {:ok, {text, 0}} ->
        text

      {:ok, {text, _some_failed}} ->
        above =
          for path <- paths, failed?(text, path), Path.dirname(path) != path, uniq: true do
            Path.dirname(path)
          end

        if above == [], do: text, else: text <> "\n" <> df(above, timeout)

      _error ->
        ""
    end
  end

  # Linux puts quotes around a name with a space.
  defp failed?(text, path), do: String.contains?(text, ["df: #{path}: ", "df: '#{path}': "])

  @doc "The least space `df -Pk` says is free, in bytes, or nil."
  @spec parse_df(String.t()) :: non_neg_integer() | nil
  def parse_df(text) do
    ~r/\s\d+\s+\d+\s+(\d+)\s+\d+%\s/
    |> Regex.scan(text, capture: :all_but_first)
    |> Enum.map(fn [kb] -> String.to_integer(kb) * 1024 end)
    |> Enum.min(fn -> nil end)
  end

  ## What macOS answers

  defp sysctl(names), do: names |> sysctl_text() |> parse_sysctl()

  # A name this macOS does not have fails the command and still prints the others.
  defp sysctl_text(names) do
    case Cmd.run_leaf("/usr/sbin/sysctl", names, timeout: @timeout) do
      {:ok, {text, _status}} -> text
      _error -> ""
    end
  end

  @doc "The whole numbers `sysctl` printed, by name."
  @spec parse_sysctl(String.t()) :: %{String.t() => integer()}
  def parse_sysctl(text) do
    for [_line, name, value] <- Regex.scan(~r/^([\w.]+): (\d+)$/m, text),
        into: %{},
        do: {name, String.to_integer(value)}
  end

  defp bytes(text) do
    case Integer.parse(text) do
      {bytes, _rest} -> bytes
      :error -> nil
    end
  end

  # These files are made by the kernel as they are read, so no disk can hold them up.
  defp file(path), do: :prim_file.read_file(path)
end
