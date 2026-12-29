defmodule Ontic.Runtime.Reaper do
  @moduledoc """
  Kills what a session leaves behind (ontic.runtime.session.req.end_cleanup).
  A harness's own process group dies with `:kill_group`, but a command that
  calls setsid leaves the group, and Claude's Bash tool starts every command
  that way (S0b). The reaper runs after the group is killed, at every
  session end and for every session Recovery ends or resumes.

  It matches two ways and takes the union, plus every descendant of a match:

    * the environment: a process whose environment carries the session's
      `ONTIC_SESSION`, from one `ps -E` scan on macOS (`/proc` on Linux).
      macOS hides the environment of SIP-protected binaries such as
      /bin/zsh, /bin/sh and /bin/sleep, even for the user's own processes
      (S0e), so this alone misses them.
    * the cwd, on Linux: an orphan of the same user whose cwd is in Ontic's own
      state directory. An orphan whose environment names another session is left
      alone. One that names none stays too, with a line in the log, when nobody
      can tell whose it is: another session works in the same folder, or a
      process that is not the session's is in its process group. A checkout is a
      folder the owner works in too, so there only the environment counts, and a
      server they started in the same folder keeps running.

  macOS has no cgroups, so nothing tells an orphan of a session from a program the owner
  started in that folder and detached. There an orphan stays, and one `lsof -d cwd` call
  finds it for the log.

  A child that left the group can hide its environment, in a checkout and on macOS too. When
  a session ends in order, `below/2` notes what runs under its harness before the harness is
  stopped, and `reap/3` ends what is left of that, wherever it works.

  Linux limits cwd matches to orphans with no terminal. An orphan's parent is
  pid 1, or the user's own systemd when Ontic runs as its service, and it is in
  Ontic's own cgroup. What a routine's command started never matches by cwd.
  It reads procfs directly and rechecks the start time before signaling.

  The idle check also matches descendants that left the harness group. It
  skips the harness group, the port processes of Erlang programs and, for Codex
  only, its direct code mode host.
  It reports matches without killing or logging.

  It logs each pid and command name it kills, and never the command line or
  environment, which can hold secrets.
  """
  require Logger

  alias Ontic.Ops.Cmd
  alias Ontic.Runtime.Reaper.Proc

  @timeout to_timeout(second: 3)

  @type found :: %{pid: pos_integer(), command: String.t()}

  @doc """
  Kills the processes `session_id` left behind under `cwd`, and those of `below/2` that
  still run; returns them.
  """
  @spec reap(String.t(), Path.t() | nil, %{pos_integer() => map()}) :: [found()]
  def reap(session_id, cwd, below \\ %{}),
    do: reap_all([%{id: session_id, cwd: cwd, below: below}])

  @doc """
  What runs below the harness `os_pid` outside its process group. Once the harness is gone,
  nothing else tells that a child with a hidden environment belongs to the session.
  """
  @spec below(String.t(), pos_integer()) :: %{pos_integer() => map()}
  def below(session_id, os_pid) do
    {procs, _, _} = snapshot = snapshot(false)
    pids = for %{pid: pid} <- scan(snapshot, session_id, nil, os_pid, nil), do: pid
    Map.take(procs, pids)
  end

  @doc "Reaps the given sessions using one shared process snapshot."
  @spec reap_all([%{id: String.t(), cwd: Path.t() | nil}]) :: [found()]
  def reap_all([]), do: []

  def reap_all(sessions) do
    snapshot =
      snapshot(Enum.any?(sessions, &(usable_cwd?(&1.cwd) and managed_cwd(&1.cwd) != nil)))

    # Sessions that end together are no strangers to each other.
    ending = Enum.map(sessions, & &1.id)

    matches =
      for %{id: id, cwd: cwd} = session <- sessions,
          below = Map.get(session, :below, %{}),
          proc <- scan(snapshot, id, cwd, nil, nil, ending, below),
          do: {proc, id}

    {procs, _, _} = snapshot
    matches = Enum.uniq_by(matches, fn {proc, _} -> proc.pid end)
    log_unsure(snapshot, sessions, ending, for({proc, _} <- matches, do: proc.pid))
    matches = signal(matches, procs, :os.type())

    for {%{pid: pid, command: command}, id} <- matches do
      Logger.warning("Ontic reaped pid #{pid} (#{command}) left by session #{id}")
    end

    Enum.map(matches, &elem(&1, 0))
  end

  defp log_unsure({procs, _, _} = snapshot, sessions, ending, matched) do
    for %{cwd: cwd} <- sessions,
        {_sure, unsure} = orphans(snapshot, ending, cwd),
        pid <- unsure,
        pid not in matched,
        uniq: true do
      Logger.warning(
        "Ontic left pid #{pid} (#{procs[pid].command}) running. It works in the folder of a session that ended, and may belong to somebody else."
      )
    end
  end

  defp signal([], _, _), do: []

  defp signal(matches, procs, {:unix, :linux}) do
    pids = for {proc, _} <- matches, do: proc.pid
    sent = Proc.signal(pids, procs, timeout())
    Enum.filter(matches, fn {proc, _} -> MapSet.member?(sent, proc.pid) end)
  end

  defp signal(matches, _, _) do
    pids = for {proc, _} <- matches, do: Integer.to_string(proc.pid)
    Cmd.run_leaf("/bin/kill", ["-KILL" | pids], timeout: timeout(), stderr_to_stdout: true)
    matches
  end

  @doc "Lists the processes left by a session outside its harness group."
  @spec leftovers(String.t(), Path.t() | nil, pos_integer() | nil, atom()) :: [found()]
  def leftovers(session_id, cwd, os_pid, harness \\ nil) do
    include_cwds? = usable_cwd?(cwd) and managed_cwd(cwd) != nil

    case Ontic.Env.get(__MODULE__, [])[:proc_root] do
      nil ->
        scan(snapshot(include_cwds?), session_id, cwd, os_pid, harness)

      root ->
        scan(Proc.snapshot(root, include_cwds?), session_id, cwd, os_pid, harness)
    end
  end

  @doc """
  The names of the programs that session `session_id` started after `since` and that still
  run: processes below its harness, whose pid is `os_pid`, or with its `ONTIC_SESSION`.
  What the harness keeps for itself, an MCP server for one, started before. `:error` when
  the processes cannot be read. It names programs and never their arguments.
  """
  @spec working(String.t(), pos_integer() | nil, DateTime.t(), atom()) ::
          {:ok, [String.t()]} | :error
  def working(session_id, os_pid, since, harness \\ nil) do
    with {:ok, procs, envs} <- aged() do
      young = DateTime.diff(DateTime.utc_now(), since, :millisecond) / 1_000
      procs = Map.reject(procs, fn {pid, _} -> envs[pid] not in [nil, session_id] end)
      own = for {pid, ^session_id} <- envs, into: MapSet.new([os_pid]), do: pid

      names =
        for pid <- descendants(own, procs),
            pid != os_pid,
            %{age: age, zombie?: false} = proc <- [procs[pid]],
            age < young,
            not code_mode_host?(proc, os_pid, harness),
            not erlang_port?(proc, os_pid),
            do: Path.basename(proc.command)

      {:ok, names |> Enum.uniq() |> Enum.sort() |> Enum.take(5)}
    end
  end

  # The processes, each with its age in seconds, and the sessions they name.
  defp aged do
    config = Ontic.Env.get(__MODULE__, [])

    cond do
      root = config[:proc_root] -> Proc.aged(root)
      config[:ps_bin] -> ps_aged()
      :os.type() == {:unix, :linux} -> Proc.aged("/proc")
      true -> ps_aged()
    end
  end

  defp ps_aged do
    with {:ok, out} <- run_output(ps_bin(), ["-A", "-o", "pid=,ppid=,stat=,etime=,comm="]) do
      procs =
        for line <- String.split(out, "\n", trim: true),
            [pid, ppid, stat, etime, command] <- [
              String.split(String.trim(line), ~r/\s+/, parts: 5)
            ],
            into: %{} do
          {String.to_integer(pid),
           %{
             ppid: String.to_integer(ppid),
             zombie?: String.starts_with?(stat, "Z"),
             # macOS takes the start's whole second from the clock's, so it can show up to a
             # second too much. In doubt a command is young and its turn goes on.
             age: elapsed(etime) - 1,
             command: command
           }}
        end

      # macOS hides many environments, and the walk below the harness needs none.
      envs = with({:ok, envs} <- session_envs(), do: envs, else: (:error -> %{}))
      {:ok, procs, envs}
    end
  end

  @doc false
  # ps prints how long a process runs as [[days-]hours:]minutes:seconds.
  @spec elapsed(String.t()) :: non_neg_integer()
  def elapsed(etime) do
    {days, time} =
      case String.split(etime, "-") do
        [days, time] -> {String.to_integer(days), time}
        [time] -> {0, time}
      end

    time
    |> String.split(":")
    |> Enum.reduce(0, &(&2 * 60 + String.to_integer(&1)))
    |> Kernel.+(days * 86_400)
  end

  defp snapshot(include_cwds?) do
    if :os.type() == {:unix, :linux},
      do: Proc.snapshot("/proc", include_cwds?),
      else: ps_snapshot(include_cwds?)
  end

  defp ps_snapshot(include_cwds?) do
    procs = processes()
    uid = own_uid()

    case session_envs() do
      {:ok, envs} ->
        dirs =
          if include_cwds? do
            for {pid, %{ppid: ppid, uid: ^uid}} <- procs,
                ppid == 1 or Map.has_key?(envs, pid),
                do: pid
          else
            []
          end

        {procs, envs, cwds(dirs)}

      :error ->
        # Never fall back to an empty env map for cwd-based reaping: without
        # knowing which orphans carry another session's ONTIC_SESSION, cwd
        # matching would kill unrelated live sessions' processes.
        {procs, %{}, []}
    end
  end

  @doc false
  def linux_leftovers(root, session_id, cwd, group) do
    scan(Proc.snapshot(root, true), session_id, cwd, group, nil)
  end

  @doc false
  def scan_snapshot(snapshot, session_id, cwd, group, harness \\ nil) do
    scan(snapshot, session_id, cwd, group, harness)
  end

  @doc false
  def managed_cwd?(cwd), do: managed_cwd(cwd) != nil

  defp managed_cwd(cwd) when is_binary(cwd) do
    state = realpath(Ontic.Paths.state_dir())
    resolved = realpath(cwd)

    cond do
      resolved == Path.join(state, "chief") ->
        cwd

      Enum.any?(
        ~w(projects threads helpers workers),
        &String.starts_with?(resolved, Path.join(state, &1) <> "/")
      ) ->
        cwd

      true ->
        nil
    end
  end

  defp managed_cwd(_), do: nil

  defp scan(snapshot, session_id, cwd, group, harness, ending \\ [], below \\ %{}) do
    {procs, envs, _dirs} = snapshot
    {by_cwd, _unsure} = orphans(snapshot, [session_id | ending], cwd)
    known = for {pid, proc} <- below, same?(proc, procs[pid]), into: MapSet.new(), do: pid

    pids =
      select(procs, %{
        session_id: session_id,
        envs: envs,
        by_cwd: MapSet.union(by_cwd, known),
        group: group,
        harness: harness,
        self_pid: String.to_integer(System.pid())
      })

    for pid <- pids, do: %{pid: pid, command: get_in(procs, [pid, :command]) || "?"}
  end

  # A pid can be given to a new process. ps on macOS names no exact start.
  defp same?(%{start: start}, now), do: match?(%{start: ^start}, now)
  defp same?(_proc, nil), do: false
  defp same?(proc, now), do: Map.delete(proc, :ppid) == Map.delete(now, :ppid)

  @doc false
  def select(
        procs,
        %{
          session_id: id,
          envs: envs,
          by_cwd: by_cwd,
          group: group,
          self_pid: self_pid
        } = scan
      ) do
    self_ancestors = ancestors(self_pid, procs)

    desktop_apps =
      for {pid, %{command: command}} <- procs,
          pid != group and not MapSet.member?(self_ancestors, pid) and protected_app?(command),
          into: MapSet.new(),
          do: pid

    protected =
      self_ancestors
      |> MapSet.union(descendants(desktop_apps, procs))

    procs = Map.reject(procs, fn {pid, _} -> Map.has_key?(envs, pid) and envs[pid] != id end)
    by_env = for {pid, ^id} <- envs, into: MapSet.new(), do: pid

    by_env
    |> MapSet.union(by_cwd)
    |> MapSet.union(escaped(group, procs))
    |> descendants(procs)
    |> MapSet.difference(protected)
    |> Enum.filter(&(&1 > 1 and Map.has_key?(procs, &1)))
    |> Enum.reject(&in_group?(&1, group, procs))
    |> Enum.reject(
      &(code_mode_host?(procs[&1], group, scan[:harness]) or erlang_port?(procs[&1], group))
    )
    |> Enum.sort()
  end

  # Never kill macOS desktop apps (.app bundles, system apps, Docker Desktop,
  # etc.) or any of their descendants, even if ONTIC_SESSION leaked via `open -a`.
  # The session's own harness can run from an app too, and its pid alone is exempt.
  # Exclude CLI runtimes inside `.framework/` bundles (such as macOS Python's
  # `Python3.framework/.../Resources/Python.app/Contents/MacOS/Python`).
  defp protected_app?(command) when is_binary(command) do
    String.starts_with?(command, [
      "/Applications/",
      "/System/Applications/",
      "/System/Library/",
      "/Library/Application Support/"
    ]) or
      String.contains?(command, "/Applications/") or
      (String.contains?(command, ".app/") and not String.contains?(command, ".framework/"))
  end

  defp protected_app?(_), do: false

  # Filter after walking descendants. Jobs started by the host still count.
  defp code_mode_host?(%{ppid: group, command: command}, group, :codex) when is_integer(group),
    do: Path.basename(command) == "codex-code-mode-host"

  defp code_mode_host?(_proc, _group, _harness), do: false

  # Every Erlang program keeps these beside it in groups of their own, a tool server
  # of the harness included. They are no work, and what they started still counts.
  defp erlang_port?(_proc, nil), do: false

  defp erlang_port?(%{command: command}, _group),
    do: Path.basename(command) in ["erl_child_setup", "inet_gethost"]

  defp escaped(nil, _procs), do: MapSet.new()

  defp escaped(group, procs) do
    MapSet.new([group])
    |> descendants(procs)
    |> MapSet.delete(group)
    |> MapSet.reject(&in_group?(&1, group, procs))
  end

  defp in_group?(_pid, nil, _procs), do: false
  defp in_group?(pid, group, procs), do: get_in(procs, [pid, :pgid]) == group

  # pid => %{ppid, pgid, uid, command}, where command is the executable's name.
  defp processes do
    out = output(ps_bin(), ["-A", "-o", "pid=,ppid=,pgid=,uid=,comm="])

    for line <- String.split(out, "\n", trim: true),
        [pid, ppid, pgid, uid, command] <- [String.split(String.trim(line), ~r/\s+/, parts: 5)],
        {pid, ""} <- [Integer.parse(pid)],
        {ppid, ""} <- [Integer.parse(ppid)],
        {pgid, ""} <- [Integer.parse(pgid)],
        {uid, ""} <- [Integer.parse(uid)],
        into: %{},
        do: {pid, %{ppid: ppid, pgid: pgid, uid: uid, command: command}}
  end

  defp own_uid do
    key = {__MODULE__, :uid}

    case :persistent_term.get(key, nil) do
      nil ->
        with {uid, ""} <- "id" |> output(["-u"]) |> String.trim() |> Integer.parse() do
          :persistent_term.put(key, uid)
          uid
        else
          _invalid -> nil
        end

      uid ->
        uid
    end
  end

  # pid => the ONTIC_SESSION its environment carries, for the user's
  # processes whose environment the OS shows.
  defp session_envs() do
    case run_output(ps_bin(), ["-A", "-ww", "-E", "-o", "pid=,command="]) do
      {:ok, out} ->
        envs =
          for line <- String.split(out, "\n", trim: true),
              [_, pid, id] <- [Regex.run(~r/^\s*(\d+)\s.*\bONTIC_SESSION=(\S+)/, line)],
              into: %{},
              do: {String.to_integer(pid), id}

        {:ok, envs}

      :error ->
        :error
    end
  end

  defp ps_bin, do: Keyword.get(Ontic.Env.get(__MODULE__, []), :ps_bin, "ps")

  defp usable_cwd?(cwd), do: is_binary(cwd) and cwd != "/"

  # The orphans in Ontic's own folder `cwd` that name no session: those that surely
  # belong to one of the sessions `ids`, and those that may be somebody else's.
  defp orphans({procs, envs, dirs}, ids, cwd) do
    {named, orphans} =
      cwd |> managed_cwd() |> in_folder(dirs) |> Enum.split_with(&Map.has_key?(envs, &1))

    orphans = MapSet.new(orphans)

    if Enum.all?(named, &(envs[&1] in ids)) do
      own = for {pid, id} <- envs, id in ids, into: orphans, do: pid
      own = descendants(own, procs)

      strangers =
        for {pid, %{pgid: group}} <- procs, pid not in own, into: MapSet.new(), do: group

      MapSet.split_with(orphans, &(marked?(procs[&1]) and procs[&1].pgid not in strangers))
    else
      {MapSet.new(), orphans}
    end
  end

  # Proc lists only orphans of Ontic's own cgroup, and only it reads a start time. An orphan
  # from ps on macOS carries no mark, so it may be the owner's.
  defp marked?(proc), do: is_map_key(proc, :start)

  defp in_folder(cwd, dirs) when is_binary(cwd) and cwd != "/" do
    # The OS reports a cwd with its symlinks resolved (/var is /private/var
    # on macOS), so the session's cwd is compared resolved too.
    roots = Enum.uniq([cwd, realpath(cwd)])

    dirs
    |> Enum.filter(fn {_pid, dir} ->
      Enum.any?(roots, &(dir == &1 or String.starts_with?(dir, &1 <> "/")))
    end)
    |> Enum.map(fn {pid, _dir} -> pid end)
  end

  defp in_folder(_cwd, _dirs), do: []

  defp cwds([]), do: []

  defp cwds(pids) do
    list = Enum.map_join(pids, ",", &Integer.to_string/1)

    # lsof's warnings go to stderr and stay out of what is parsed.
    output("lsof", ["-a", "-d", "cwd", "-Fpn", "-p", list]) |> parse_lsof()
  end

  defp output(exe, args) do
    case Cmd.run_leaf(exe, args, timeout: timeout()) do
      {:ok, {out, _code}} -> out
      {:error, _reason} -> ""
    end
  end

  defp run_output(exe, args) do
    case Cmd.run_leaf(exe, args, timeout: timeout()) do
      {:ok, {out, 0}} -> {:ok, out}
      {:ok, {_out, _code}} -> :error
      {:error, _reason} -> :error
    end
  end

  @doc false
  def timeout,
    do: Ontic.Env.get(__MODULE__, []) |> Keyword.get(:timeout, @timeout)

  @doc false
  # lsof -Fpn prints a "p<pid>" line, then an "fcwd" line, then the
  # "n<cwd>" line of that pid. An f line keeps the pid. Any other line, or a
  # pid that does not parse, is skipped, and so is an n line with no good pid
  # before it.
  @spec parse_lsof(String.t()) :: [{pos_integer(), Path.t()}]
  def parse_lsof(out) do
    out
    |> String.split("\n", trim: true)
    |> Enum.reduce({nil, []}, fn
      "p" <> pid, {_, acc} ->
        case Integer.parse(pid) do
          {pid, ""} -> {pid, acc}
          _ -> {nil, acc}
        end

      "f" <> _fd, state ->
        state

      "n" <> dir, {pid, acc} when is_integer(pid) ->
        {pid, [{pid, dir} | acc]}

      _line, {_pid, acc} ->
        {nil, acc}
    end)
    |> elem(1)
  end

  defp realpath(path), do: path |> resolve_all(0) |> elem(0)

  # The hop count runs through every link followed, a link's target
  # included, so a symlink cycle stops after 32 hops.
  defp resolve_all(path, hops) do
    path
    |> Path.expand()
    |> Path.split()
    |> Enum.reduce({"/", hops}, fn
      "/", acc -> acc
      part, {dir, hops} -> resolve(Path.join(dir, part), hops)
    end)
  end

  defp resolve(path, hops) when hops < 32 do
    case File.read_link(path) do
      {:ok, target} -> target |> Path.expand(Path.dirname(path)) |> resolve_all(hops + 1)
      {:error, _} -> {path, hops}
    end
  end

  defp resolve(path, hops), do: {path, hops}

  defp descendants(roots, procs) do
    children = Enum.group_by(procs, fn {_pid, p} -> p.ppid end, fn {pid, _p} -> pid end)
    walk(MapSet.to_list(roots), children, roots)
  end

  defp walk([], _children, seen), do: seen

  defp walk([pid | rest], children, seen) do
    new = children |> Map.get(pid, []) |> Enum.reject(&MapSet.member?(seen, &1))
    walk(new ++ rest, children, Enum.reduce(new, seen, &MapSet.put(&2, &1)))
  end

  defp ancestors(pid, procs, acc \\ MapSet.new()) do
    case procs do
      %{^pid => %{ppid: ppid}} when ppid > 1 -> ancestors(ppid, procs, MapSet.put(acc, pid))
      _ -> MapSet.put(acc, pid)
    end
  end
end
