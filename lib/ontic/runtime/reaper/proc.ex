defmodule Ontic.Runtime.Reaper.Proc do
  @moduledoc "Linux process snapshot. Only inspect processes owned by the service user."

  require Logger

  def snapshot(root, include_cwds?) do
    with {:ok, %{uid: uid}} <- File.stat(Path.join(root, "self")),
         {:ok, names} <- File.ls(root) do
      {procs, envs} = processes(root, names, uid)
      {procs, envs, if(include_cwds?, do: cwds(root, procs, envs), else: [])}
    else
      _ -> {%{}, %{}, []}
    end
  end

  # The kernel counts a start in hundredths of a second since boot, on every machine.
  @ticks 100

  @doc "The user's processes, each with its age in seconds, and the sessions they name."
  def aged(root) do
    with {:ok, text} <- File.read(Path.join(root, "uptime")),
         {up, _rest} <- Float.parse(text),
         {procs, envs, _cwds} when procs != %{} <- snapshot(root, false) do
      {:ok, Map.new(procs, fn {pid, p} -> {pid, Map.put(p, :age, up - p.start / @ticks)} end),
       envs}
    else
      _ -> :error
    end
  end

  defp processes(root, names, uid) do
    Enum.reduce(names, {%{}, %{}}, fn name, {procs, envs} = acc ->
      dir = Path.join(root, name)

      with {pid, ""} when pid > 1 <- Integer.parse(name),
           {:ok, %{uid: ^uid, type: :directory}} <- File.lstat(dir),
           {:ok, proc} <- stat(dir, name) do
        proc = Map.put(proc, :uid, uid)
        session = session(dir)
        envs = if session, do: Map.put(envs, pid, session), else: envs
        {Map.put(procs, pid, proc), envs}
      else
        _ -> acc
      end
    end)
  end

  # Where each process that names a session works, and each orphan that names none.
  defp cwds(root, procs, envs) do
    own = cgroup(root, "self")

    for {pid, proc} <- procs,
        is_binary(envs[pid]) or
          (envs[pid] == nil and proc.tty == 0 and orphan?(root, pid, proc, procs, own)),
        {:ok, cwd} <- [File.read_link(Path.join([root, to_string(pid), "cwd"]))],
        do: {pid, cwd}
  end

  # What a session starts stays in Ontic's cgroup. A program from a login of the
  # owner is in another one.
  defp orphan?(root, pid, %{ppid: 1}, _procs, own),
    do: own == nil or cgroup(root, pid) == own

  # The user's own systemd takes over the orphans of its services. It is also the
  # living parent of each service, and those are in cgroups of their own.
  defp orphan?(root, pid, %{ppid: parent}, procs, own) do
    match?(%{ppid: 1, command: "systemd"}, procs[parent]) and own != nil and
      cgroup(root, pid) == own
  end

  defp cgroup(root, pid) do
    case File.read(Path.join([root, to_string(pid), "cgroup"])) do
      {:ok, text} when text != "" -> text
      _ -> nil
    end
  end

  def current?(pid, %{uid: uid, start: start}, root \\ "/proc") do
    name = Integer.to_string(pid)
    dir = Path.join(root, name)

    with {:ok, %{uid: ^uid}} <- File.stat(Path.join(root, "self")),
         {:ok, %{uid: ^uid, type: :directory}} <- File.lstat(dir),
         {:ok, %{start: ^start}} <- stat(dir, name) do
      true
    else
      _ -> false
    end
  end

  def signal(pids, procs, timeout) do
    targets = for pid <- pids, current?(pid, procs[pid]), do: "#{pid}:#{procs[pid].start}"
    signal_targets(targets, timeout)
  end

  defp signal_targets([], _), do: MapSet.new()

  defp signal_targets(targets, timeout) do
    helper = Application.app_dir(:ontic, "priv/bin/ontic-reap.py")

    case Ontic.Ops.Cmd.run_leaf("/usr/bin/python3", ["-IS", helper | targets], timeout: timeout) do
      {:ok, {out, code}} ->
        if code != 0 do
          reason = Map.get(%{1 => "EPERM", 38 => "ENOSYS"}, code, "errno #{code}")

          Logger.warning(
            "Linux pidfd cleanup failed (#{reason}). Check kernel support and service permissions."
          )
        end

        MapSet.new(String.split(out), &String.to_integer/1)

      {:error, reason} ->
        Logger.warning("Linux reaper could not run /usr/bin/python3: #{inspect(reason)}")
        MapSet.new()
    end
  end

  # Linux comm truncates the direct Codex helper at 15 bytes. Never log argv.
  defp command(dir, name) do
    if code_host?(dir),
      do: "codex-code-mode-host",
      else: String.replace(name, ~r/[[:cntrl:]]/, "?")
  end

  defp code_host?(dir) do
    exe =
      case File.read_link(Path.join(dir, "exe")) do
        {:ok, file} -> Path.basename(String.replace_suffix(file, " (deleted)", ""))
        _ -> nil
      end

    exe == "codex-code-mode-host" or
      case File.read(Path.join(dir, "cmdline")) do
        {:ok, bytes} ->
          [first | _] = :binary.split(bytes, <<0>>)
          first != "" and Path.basename(first) == "codex-code-mode-host"

        _ ->
          false
      end
  end

  # comm can contain spaces, newlines and right parentheses. starttime is
  # field 22 and distinguishes a reused PID before dispatching a signal.
  defp stat(dir, name) do
    with {:ok, text} <- File.read(Path.join(dir, "stat")),
         [^name, command, state, fields] <-
           Regex.run(~r/\A(\d+) \((.*)\) (\S) (.*)\z/s, text, capture: :all_but_first),
         [parent, group, _sid, tty | _] = parts <- String.split(fields),
         {ppid, ""} <- Integer.parse(parent),
         {pgid, ""} <- Integer.parse(group),
         {tty, ""} <- Integer.parse(tty),
         start when is_binary(start) <- Enum.at(parts, 18),
         {start, ""} <- Integer.parse(start) do
      {:ok,
       %{
         ppid: ppid,
         pgid: pgid,
         tty: tty,
         start: start,
         zombie?: state == "Z",
         command: command(dir, command)
       }}
    else
      _ -> :error
    end
  end

  # A process of a routine's command (Ontic.CommandRoutines.Environment) names no
  # session, but it is known to be nobody's leftover.
  defp session(dir) do
    with {:ok, bytes} <- File.read(Path.join(dir, "environ")) do
      lines = :binary.split(bytes, <<0>>, [:global])

      case for("ONTIC_SESSION=" <> id <- lines, do: id) do
        [] -> if Enum.any?(lines, &String.starts_with?(&1, "ONTIC_RUN_ID=")), do: :unknown
        [id] when id != "" -> id
        _ -> :unknown
      end
    else
      _ -> :unknown
    end
  end
end
