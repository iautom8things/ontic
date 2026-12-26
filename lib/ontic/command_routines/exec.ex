defmodule Ontic.CommandRoutines.Exec do
  @moduledoc """
  All work with the system for command routines (ontic.command_routines): the
  run's folder, its process and the signals. Nothing else starts a process or
  writes to that folder.

  The state of a try is the name of one file in its folder, `state.new`,
  `state.running.PID`, `state.exit.CODE.UNIX`, `state.stopped.CODE.UNIX`,
  `state.limit.CODE.UNIX` or `state.dropped`. A rename is atomic, so it is also the
  lock that lets one runner start. `state.new` is made once per try.

  Callers go through `impl/0`. Config `config :ontic, Ontic.CommandRoutines, exec:
  module` replaces it, and tests get one that starts nothing. No log line here ever
  holds the script, the environment or a command line.
  """
  alias Ontic.CommandRoutines
  alias Ontic.CommandRoutines.{Environment, Run, Runner}
  alias Ontic.Ops.{Cmd, Disk}
  alias Ontic.Paths

  require Logger

  # erlexec takes a start in one message of at most 64 KB. A larger one would
  # crash it, and every agent session with it.
  @message_bytes 60_000
  @launcher_ms 5_000
  # A full disk refuses even a rename. It still takes a delete, so the runner deletes
  # this much right before it leaves the exit code.
  @spare_bytes 1024 * 1024
  @day_seconds 24 * 3600

  @type file ::
          :none
          | :new
          | :dropped
          | {:running, pos_integer()}
          | {:ended, :exit | :stopped | :limit, 0..255, DateTime.t()}
  @type process :: :alive | :gone | :unknown | :none

  @callback launch(Run.t(), [Environment.pair()]) ::
              {:ok, group_id :: pos_integer()} | {:error, String.t()}
  @callback look(Run.t()) :: %{file: file(), process: process()}
  @callback group(pid :: pos_integer()) :: pos_integer() | nil
  @callback ask_stop(pid :: pos_integer()) :: :ok
  @callback kill_leftovers(Run.t()) :: :ok
  @callback drop(Run.t()) :: :dropped | :taken
  @callback boot_id() :: String.t() | nil
  @callback remove(run_id :: String.t()) :: :ok
  @callback orphans(DateTime.t()) :: [run_id :: String.t()]

  @behaviour __MODULE__

  @doc "The module that does the work here."
  @spec impl() :: module()
  def impl, do: Ontic.Env.get(CommandRoutines, [])[:exec] || __MODULE__

  @doc "The folder of a run's try."
  @spec dir(String.t(), pos_integer()) :: Path.t()
  def dir(run_id, attempt), do: Path.join(root(run_id), to_string(attempt))

  @doc """
  Starts the runner for the run's current try. It makes the folder only when there
  is none, so a second call can't start the command twice. The error is a sentence
  for the owner. It refuses unless `Ontic.CommandRoutines.background?/0`.
  """
  @impl __MODULE__
  def launch(%Run{} = run, env) do
    dir = dir(run.id, run.attempt)

    with :ok <- allowed(),
         :ok <- check_folder(run.folder),
         :ok <- prepare(run, dir),
         do: run |> Runner.argv(dir, runner_opts()) |> start(env)
  end

  @doc """
  What the files of the current try say and whether its process lives. It looks at
  the process first, so a run that ends in between is not taken for lost.
  `:unknown` means the system gave no answer.
  """
  @impl __MODULE__
  def look(%Run{} = run) do
    dir = dir(run.id, run.attempt)
    pid = running_pid(state(dir, run)) || run.pid
    process = process(pid, run)

    case state(dir, run) do
      # The runner took the run between the two reads.
      {:running, other} when other != pid -> look(run)
      file -> %{file: file, process: process}
    end
  end

  @doc """
  The process group of the runner `pid`, or nil without an answer. It is what to
  save with the pid: the group `launch/2` answers may be that of a second runner
  that found the run taken.
  """
  @impl __MODULE__
  def group(pid) when is_integer(pid) do
    with {:ok, {out, 0}} <- ps(["-o", "pgid=", "-p", to_string(pid)]),
         {group, ""} <- out |> String.trim() |> Integer.parse() do
      group
    else
      _no_answer -> nil
    end
  end

  @doc "Asks the runner `pid` to stop its command."
  @impl __MODULE__
  def ask_stop(pid) when is_integer(pid) and pid > 1, do: kill("USR1", pid)

  @doc """
  Kills what is left of the run's process group, unless its number was reused. The
  first shell of a run led the group and is long gone, so a leader is somebody else's.
  """
  @impl __MODULE__
  def kill_leftovers(%Run{group_id: group}) when is_integer(group) and group > 1 do
    with {:ok, {out, 0}} <- ps(["-A", "-o", "pid=,pgid="]) do
      members = for [pid, id] <- rows(out), id == to_string(group), do: pid
      if members != [] and to_string(group) not in members, do: kill("KILL", -group)
    end

    :ok
  end

  def kill_leftovers(%Run{}), do: :ok

  @doc "Gives up on a try no runner took. `:taken` means a slow runner has it after all."
  @impl __MODULE__
  def drop(%Run{} = run) do
    dir = dir(run.id, run.attempt)
    _none = File.rm(Path.join(dir, "spare"))
    _taken_or_gone = File.rename(Path.join(dir, "state.new"), Path.join(dir, "state.dropped"))
    if state(dir, run) in [:none, :dropped], do: :dropped, else: :taken
  end

  @doc "What tells this boot of the machine from the one before, or nil."
  @impl __MODULE__
  def boot_id do
    with nil <- :persistent_term.get(__MODULE__, nil),
         id when is_binary(id) <- read_boot_id(:os.type()) do
      :persistent_term.put(__MODULE__, id)
      id
    end
  end

  @doc "Deletes the folder of a run."
  @impl __MODULE__
  def remove(run_id) do
    with {:error, reason, _path} <- run_id |> Ecto.UUID.cast!() |> root() |> File.rm_rf() do
      Logger.warning("Ontic could not delete the folder of command run #{run_id}: #{reason}")
    end

    :ok
  end

  @doc "The runs whose folder is older than a day at `now` and has no live runner."
  @impl __MODULE__
  def orphans(now) do
    old = for id <- run_ids(), old?(id, now), do: id

    with [_ | _] <- old,
         {:ok, {commands, 0}} <- ps(["-A", "-ww", "-o", "command="]) do
      {live, orphans} = Enum.split_with(old, &String.contains?(commands, mark(&1)))

      for id <- live do
        Logger.warning("Command run #{id} is older than a day and still runs. Its folder stays.")
      end

      orphans
    else
      _none_or_no_answer -> []
    end
  end

  ## Launch

  defp allowed do
    if CommandRoutines.background?(),
      do: :ok,
      else: {:error, "This Ontic starts no commands."}
  end

  # A folder macOS guards may give no answer. Then the command finds out itself.
  defp check_folder(folder) do
    case folder |> Paths.expand_home(Paths.home()) |> Disk.stat() do
      {:ok, %File.Stat{type: :directory}} -> :ok
      {:ok, _file} -> {:error, "#{folder} is not a folder."}
      {:error, gone} when gone in [:enoent, :enotdir] -> {:error, no_folder(folder)}
      {:error, _no_answer} -> :ok
    end
  end

  defp no_folder(folder), do: "The folder #{folder} does not exist."

  # The folder is whole when it is there, and state.new is made here alone.
  defp prepare(run, dir) do
    new = dir <> ".tmp"

    with false <- File.dir?(dir),
         {:ok, _old} <- File.rm_rf(new),
         :ok <- File.mkdir_p(new),
         :ok <- File.chmod(new, 0o700),
         :ok <- make(new, "script", run.script, 0o700),
         :ok <- make(new, "output.log", "", 0o600),
         :ok <- make(new, "result.md", "", 0o600),
         :ok <- make(new, "spare", :binary.copy(<<0>>, @spare_bytes), 0o600),
         :ok <- make(new, "state.new", "", 0o600),
         :ok <- File.rename(new, dir) do
      :ok
    else
      true -> :ok
      {:error, reason, _path} -> {:error, unprepared(reason)}
      {:error, reason} -> if File.dir?(dir), do: :ok, else: {:error, unprepared(reason)}
    end
  end

  defp make(dir, name, text, mode) do
    path = Path.join(dir, name)
    with :ok <- File.write(path, text), do: File.chmod(path, mode)
  end

  defp unprepared(reason) when reason in [:enospc, :edquot],
    do: "The disk is full, so it could not start."

  defp unprepared(reason),
    do: "Ontic could not make its folder: #{:file.format_error(reason)}."

  # No :kill_group and never :exec.manage/2: with either one, the next restart of
  # Ontic would end the command.
  defp start(argv, env, retry? \\ true) do
    options = [{:group, 0}, :monitor, {:cd, "/"}, {:env, [:clear | env]}]

    with true <- :erlang.external_size({argv, options}) <= @message_bytes,
         {:ok, pid, group} <- :exec.run(argv, options) do
      case launcher_exit(pid, group) do
        :normal -> {:ok, group}
        # macOS can refuse the group, and then nothing ran. If something did, the
        # second runner finds the run taken and ends.
        _refused when retry? -> start(argv, env, false)
        _refused -> {:error, "The system could not start it."}
      end
    else
      false -> {:error, "Its environment is too large."}
      {:error, _reason} -> {:error, "The system could not start it."}
    end
  end

  defp launcher_exit(pid, group) do
    receive do
      {:DOWN, ^group, :process, ^pid, reason} -> reason
    after
      @launcher_ms -> :normal
    end
  end

  defp runner_opts, do: Ontic.Env.get(CommandRoutines, [])[:runner] || []

  ## Look

  # A rename that lands while the folder is read can hide both names, so an empty
  # answer is read once more.
  defp state(dir, run) do
    with nil <- read_state(dir, run), nil <- read_state(dir, run), do: :none
  end

  defp read_state(dir, run) do
    case File.ls(dir) do
      {:ok, names} -> names |> Enum.map(&parse(&1, run)) |> Enum.find(& &1)
      {:error, :enoent} -> nil
      {:error, reason} -> raise File.Error, reason: reason, action: "list", path: dir
    end
  end

  defp parse("state." <> name, run) do
    case String.split(name, ".") do
      ["new"] -> :new
      ["dropped"] -> :dropped
      ["running", pid] -> {:running, String.to_integer(pid)}
      ["exit", code | at] -> {:ended, :exit, String.to_integer(code), ended_at(at, run)}
      ["stopped", code | at] -> {:ended, :stopped, String.to_integer(code), ended_at(at, run)}
      ["limit", code | at] -> {:ended, :limit, String.to_integer(code), ended_at(at, run)}
      _unknown -> nil
    end
  end

  defp parse(_name, _run), do: nil

  # A clock that was set back can put the end before the start.
  defp ended_at(at, run) do
    ended =
      with [seconds] <- at,
           {seconds, ""} <- Integer.parse(seconds),
           {:ok, ended} <- DateTime.from_unix(seconds * 1_000_000, :microsecond) do
        ended
      else
        _unreadable -> DateTime.utc_now()
      end

    if run.started_at, do: Enum.max([ended, run.started_at], DateTime), else: ended
  end

  defp running_pid({:running, pid}), do: pid
  defp running_pid(_file), do: nil

  defp process(nil, _run), do: :none

  # The runner's own arguments hold its folder, so a pid that was reused can't match.
  # ps writes letters outside ASCII in its own way, so only the end of the path counts.
  defp process(pid, run) do
    case ps(["-ww", "-o", "command=", "-p", to_string(pid)]) do
      {:ok, {command, 0}} ->
        if String.contains?(command, "#{mark(run.id)}#{run.attempt}"), do: :alive, else: :gone

      {:ok, {"", 1}} ->
        :gone

      _no_answer ->
        :unknown
    end
  end

  ## The system

  defp root(run_id), do: Path.join([Paths.state_dir(), "command-runs", run_id])

  defp mark(run_id), do: "command-runs/#{run_id}/"

  defp run_ids do
    case Paths.state_dir() |> Path.join("command-runs") |> File.ls() do
      {:ok, names} -> Enum.filter(names, &match?({:ok, _id}, Ecto.UUID.cast(&1)))
      {:error, _none} -> []
    end
  end

  defp old?(run_id, now) do
    case File.stat(root(run_id), time: :posix) do
      {:ok, %File.Stat{mtime: made}} -> DateTime.to_unix(now) - made > @day_seconds
      {:error, _gone} -> false
    end
  end

  defp read_boot_id({:unix, :darwin}) do
    case Cmd.run_leaf("/usr/sbin/sysctl", ["-n", "kern.bootsessionuuid"], timeout: 5_000) do
      {:ok, {id, 0}} -> String.trim(id)
      _no_answer -> nil
    end
  end

  defp read_boot_id(_linux) do
    case File.read("/proc/sys/kernel/random/boot_id") do
      {:ok, id} -> String.trim(id)
      {:error, _reason} -> nil
    end
  end

  defp ps(args), do: Cmd.run_leaf("ps", args, timeout: 5_000)

  defp rows(out), do: for(line <- String.split(out, "\n", trim: true), do: String.split(line))

  # A minus before the number means its group, and -- keeps Linux from reading it as an option.
  defp kill(signal, target) do
    Cmd.run_leaf("/bin/kill", ["-#{signal}", "--", to_string(target)], stderr_to_stdout: true)
    :ok
  end
end
