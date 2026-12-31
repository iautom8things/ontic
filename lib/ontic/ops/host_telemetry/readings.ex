defmodule Ontic.Ops.HostTelemetry.Readings do
  @moduledoc """
  What `Ontic.Ops.HostTelemetry` reads. Linux answers from `/proc` and `/sys` with no command
  but `df`. macOS answers from `sysctl`, `vm_stat` and `ps`, each under a one second deadline.
  """
  alias Ontic.Ops.Capacity.Readings, as: Machine
  alias Ontic.Ops.{Cmd, DiskWatch}
  alias Ontic.Ops.HostTelemetry.Working
  alias Ontic.Paths

  @timeout to_timeout(second: 1)

  @type procs :: %{pos_integer() => Working.proc()}

  @doc "The functions `Ontic.Ops.HostTelemetry` reads with, by what each reads."
  @spec all() :: %{atom() => function()}
  def all do
    %{ticks: ticks, kinds: kinds} = Machine.all()

    %{
      now: fn -> System.monotonic_time(:millisecond) end,
      clock: fn -> System.os_time(:millisecond) end,
      kinds: kinds,
      cpu: fn -> cpu(ticks.()) end,
      memory: fn -> memory(:os.type()) end,
      disk: &disk/0,
      trees: fn -> trees(Ontic.Runtime.harness_processes()) end,
      name: &Working.name/2
    }
  end

  ## The processor

  # The {busy, all} counts of all cores together.
  defp cpu([_ | _] = cores),
    do:
      {cores |> Enum.map(&elem(&1, 0)) |> Enum.sum(),
       cores |> Enum.map(&elem(&1, 1)) |> Enum.sum()}

  # In a container with a CPU limit the counts are the host's, so it is what ours used of the limit.
  defp cpu(_none) do
    with {:ok, max} <- file("/sys/fs/cgroup/cpu.max"),
         {:ok, stat} <- file("/sys/fs/cgroup/cpu.stat"),
         do: limited(max, stat, System.monotonic_time(:microsecond)),
         else: (_missing -> nil)
  end

  @doc "The {used, allowed} microseconds of a container by `cpu.max` and `cpu.stat` at `now`, or nil."
  @spec limited(String.t(), String.t(), integer()) :: {non_neg_integer(), integer()} | nil
  def limited(max, stat, now) do
    with [quota, period] <- String.split(max),
         {quota, ""} <- Integer.parse(quota),
         {period, ""} when period > 0 <- Integer.parse(period),
         [_line, used] <- Regex.run(~r/^usage_usec (\d+)$/m, stat) do
      {String.to_integer(used), div(now * quota, period)}
    else
      _no_limit -> nil
    end
  end

  ## Memory and swap

  defp memory({:unix, :linux}) do
    info = with {:ok, text} <- file("/proc/meminfo"), do: linux_memory(text)
    limit = with {:ok, text} <- file("/sys/fs/cgroup/memory.max"), do: whole(text)
    used = with {:ok, text} <- file("/sys/fs/cgroup/memory.current"), do: whole(text)
    stall = with {:ok, text} <- file("/proc/pressure/memory"), do: stall(text)

    if(is_map(info), do: info, else: %{})
    |> within(limit, used)
    |> Map.put(:memory_stall, if(is_float(stall), do: stall))
  end

  defp memory({:unix, :darwin}) do
    names = ["hw.memsize", "kern.memorystatus_vm_pressure_level", "vm.swapusage"]
    mac_memory(command("/usr/sbin/sysctl", names), command("/usr/bin/vm_stat", []))
  end

  defp memory(_other), do: %{}

  # In a container the parts are the host's and would not add up.
  defp within(info, limit, used) do
    case Machine.within(info, limit, used) do
      ^info -> info
      inside -> Map.drop(inside, [:memory_app, :memory_cached])
    end
  end

  @doc "The memory and the swap in the text of `/proc/meminfo`, in bytes."
  @spec linux_memory(String.t()) :: map()
  def linux_memory(text) do
    kb =
      for [_line, name, n] <- Regex.scan(~r/^(\w+):\s+(\d+) kB$/m, text),
          into: %{},
          do: {name, String.to_integer(n) * 1024}

    cached = for name <- ["Buffers", "Cached", "SReclaimable"], n = kb[name], do: n
    cached = if cached != [], do: Enum.sum(cached)
    total = kb["MemTotal"]

    %{
      memory_total: total,
      memory_free: kb["MemAvailable"],
      memory_cached: cached,
      memory_app:
        if(total && kb["MemFree"] && cached, do: max(total - kb["MemFree"] - cached, 0)),
      swap_total: kb["SwapTotal"],
      swap_used:
        if(kb["SwapTotal"] && kb["SwapFree"], do: max(kb["SwapTotal"] - kb["SwapFree"], 0))
    }
  end

  @doc "The percent of the last 10 seconds some task waited, in a file of `/proc/pressure`, or nil."
  @spec stall(String.t()) :: float() | nil
  def stall(text) do
    with [_all, percent] <- Regex.run(~r/^some avg10=(\d+\.\d+)/m, text),
         do: String.to_float(percent)
  end

  @doc """
  The memory and the swap macOS has, from what `sysctl` and `vm_stat` print. Used is what
  Activity Monitor adds up: the apps' own pages, wired ones and what the compressor holds.
  """
  @spec mac_memory(String.t(), String.t()) :: map()
  def mac_memory(sysctl, vm_stat) do
    values = Machine.parse_sysctl(sysctl)
    total = values["hw.memsize"]
    pages = pages(vm_stat)
    app = app(pages)
    wired = pages["Pages wired down"]
    compressed = pages["Pages occupied by compressor"]
    swap = swap(sysctl)

    %{
      memory_total: total,
      memory_free:
        if(total && app && wired && compressed, do: max(total - app - wired - compressed, 0)),
      memory_app: app,
      memory_wired: wired,
      memory_compressed: compressed,
      memory_level: Machine.mac_memory(values).memory_level,
      swap_total: swap["total"],
      swap_used: swap["used"]
    }
  end

  defp app(%{"Anonymous pages" => anonymous} = pages),
    do: max(anonymous - Map.get(pages, "Pages purgeable", 0), 0)

  defp app(pages), do: pages["Pages active"]

  defp pages(text) do
    case Regex.run(~r/page size of (\d+) bytes/, text) do
      [_all, size] ->
        for [_line, name, n] <- Regex.scan(~r/^"?([^":\n]+)"?:\s+(\d+)\.$/m, text),
            into: %{},
            do: {name, String.to_integer(n) * String.to_integer(size)}

      nil ->
        %{}
    end
  end

  # "vm.swapusage: total = 4096.00M  used = 1434.25M  free = 2661.75M  (encrypted)". Some
  # locales write a decimal comma.
  defp swap(text) do
    line = Regex.run(~r/^vm\.swapusage:.*$/m, text) || [""]

    for [_all, name, n] <- Regex.scan(~r/(total|used) = (\d+[.,]\d+)M/, hd(line)), into: %{} do
      {name, round(String.to_float(String.replace(n, ",", ".")) * 2 ** 20)}
    end
  end

  ## The disk

  # The fullest of the disks that worktrees land on, or the one Ontic itself writes to.
  defp disk do
    roots = with [] <- Machine.roots(), do: [Paths.state_dir()]

    case roots |> Machine.df(@timeout) |> DiskWatch.parse() do
      [] ->
        %{}

      disks ->
        disk = Enum.min_by(disks, & &1.free)
        %{disk_total: disk.size, disk_free: max(disk.free, 0)}
    end
  end

  ## The processes

  # Listing them costs the most of a reading, so without a harness nobody looks.
  defp trees([]), do: %{}

  # No machine runs none, so none at all is a reading that failed.
  defp trees(roots) do
    case procs(:os.type()) do
      none when none == %{} -> nil
      procs -> Working.trees(roots, procs)
    end
  end

  defp procs({:unix, :linux}) do
    page = page_size()

    with {:ok, names} <- :prim_file.list_dir("/proc") do
      for name <- names,
          {pid, ""} <- [Integer.parse(to_string(name))],
          {:ok, text} <- [file("/proc/#{pid}/stat")],
          proc = proc(text, page),
          into: %{},
          do: {pid, proc}
    else
      _none -> %{}
    end
  end

  defp procs({:unix, :darwin}),
    do: "/bin/ps" |> command(["-A", "-o", "pid=,ppid=,pgid=,%cpu=,rss="]) |> ps()

  defp procs(_other), do: %{}

  @doc "One process in the text of its `/proc/<pid>/stat`, or nil. Its name can hold spaces and parentheses."
  @spec proc(String.t(), pos_integer()) :: Working.proc() | nil
  def proc(text, page) do
    with [_all, rest] <- Regex.run(~r/\A\d+ \(.*\) \S (.*)\z/s, text),
         fields = String.split(rest),
         [ppid, pgid, user, system, rss] <-
           for(at <- [0, 1, 10, 11, 20], n = Enum.at(fields, at), do: whole(n)) do
      %{ppid: ppid, pgid: pgid, ticks: user + system, cpu: nil, rss: max(rss, 0) * page}
    else
      _odd -> nil
    end
  end

  @doc "The processes in what `ps -o pid=,ppid=,pgid=,%cpu=,rss=` prints, with their percent of one core."
  @spec ps(String.t()) :: procs()
  def ps(text) do
    for line <- String.split(text, "\n"),
        [pid, ppid, pgid, cpu, rss] <- [String.split(line)],
        {cpu, ""} <- [Float.parse(String.replace(cpu, ",", "."))],
        into: %{} do
      proc = %{ppid: whole(ppid), pgid: whole(pgid), ticks: nil, cpu: cpu, rss: whole(rss) * 1024}
      {whole(pid), proc}
    end
  end

  # What the kernel tells each program at its start: pairs of numbers, 6 being the page size.
  defp page_size do
    case file("/proc/self/auxv") do
      {:ok, bytes} ->
        Enum.find_value(for(<<key::native-64, n::native-64 <- bytes>>, do: {key, n}), 4096, fn
          {6, n} -> n
          _other -> nil
        end)

      _none ->
        4096
    end
  end

  # A name this macOS does not have fails the command and still prints the others.
  defp command(program, args) do
    case Cmd.run_leaf(program, args, timeout: @timeout) do
      {:ok, {text, _status}} -> text
      _error -> ""
    end
  end

  defp whole(text) do
    case Integer.parse(text) do
      {n, _rest} -> n
      :error -> nil
    end
  end

  # These files are made by the kernel as they are read, so no disk can hold them up.
  defp file(path), do: :prim_file.read_file(path)
end
