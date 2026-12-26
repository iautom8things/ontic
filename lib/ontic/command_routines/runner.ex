defmodule Ontic.CommandRoutines.Runner do
  @moduledoc """
  The shell runner of a command (ontic.command_routines.req.runner). It owns the
  time limit, the stop, the log's size and the exit code, so all four hold while
  Ontic is down or restarts. Its texts travel as arguments and not as files of
  the release, since an update deletes old releases while a command may still run.

  Two shells do the work. The first one leads the process group, puts the runner in
  the background and exits, so the runner belongs to nobody Ontic's restart ends.
  The runner starts the command, waits for it and leaves the end as a file name
  (`Ontic.CommandRoutines.Exec`). Before that it deletes a spare file, because a full
  disk refuses a rename and still takes a delete.

  What must stay as it is:

    * Every variable starts with `ontic_`, and the form refuses such names. A shell
      hands an imported variable on when it assigns it, so a `run=$1` here would
      replace the `run` a person set.
    * The clock counts its own ticks. Time asleep and a clock change cost nothing.
    * A stop is USR1 and not TERM, because scripts end with `trap 'kill 0' EXIT`
      and the runner has to live through that.
    * The runner's own shell says nothing in the log, so the last line is the command's.
    * The runner stays in "/". A process without a parent in an agent's folder is
      ended with that agent's session (`Ontic.Runtime.Reaper`).
    * `kill -s TERM -- "-$g"` is the form that sh, bash and dash all take.
  """
  alias Ontic.CommandRoutines.{Limits, Run}
  alias Ontic.Paths

  @launch ~S"""
  ulimit -Sn 8192 2>/dev/null; ontic_run=$1; shift
  /usr/bin/nice -n 10 "$0" -c "$ontic_run" ontic-run $$ "$@" >>"$1/output.log" 2>&1 </dev/null &
  """

  @run ~S"""
  ontic_g=$1 ontic_dir=$2 ontic_cwd=$3 ontic_limit=$4 ontic_path=$PATH
  ontic_tick=$5 ontic_grace=$6 ontic_last=$7 ontic_max=$8 ontic_keep=$9; shift 9
  PATH=/usr/bin:/bin:/usr/sbin:/sbin:$PATH
  ontic_log=$ontic_dir/output.log ontic_why=exit
  exec 3>&2 2>/dev/null                 # only the command speaks in the log

  # The run's state is the name of one file. A rename is atomic, so one runner gets the run.
  mark() { mv "$ontic_dir/state.$1" "$ontic_dir/state.$2"; }

  # "pid group start" for every process that is, or descends from, one in $1.
  # An empty $1 matches nothing.
  tree() {
    { printf '%s\n' "$1"; echo =; ps -A -o pid=,ppid=,pgid=,stat=,lstart=; } | awk '
      /^=$/ { live = 1; next }
      !live { if ($0 != "") root[$0]; next }
      $4 !~ /Z/ { p = $1; up[p] = $2; g = $3; $1 = $2 = $3 = $4 = ""; sub(/^ +/, ""); line[p] = p " " g " " $0 }
      END { for (p in line) { q = p; for (n = 0; q > 1 && n < 99; n++) {
              if (q in root || line[q] in root) { print line[p]; break }
              q = up[q] } } }'
  }

  trap : TERM INT HUP                   # the command may signal its own group
  trap 'ontic_why=stopped' USR1         # Ontic asks for a stop
  trap '[ $ontic_why != exit ] || ontic_why=limit' USR2    # the clock below
  mark new "running.$$" || exit 0       # another runner has this run

  [ ! -x /usr/bin/caffeinate ] || /usr/bin/caffeinate -i -w $$ &
  (trap - TERM INT HUP USR1 USR2; PATH=$ontic_path; cd "$ontic_cwd" || exit 126; exec "$@") 2>&3 3>&- & ontic_c=$!

  # Counts awake time and keeps the log small, with or without Ontic.
  (
    trap '' TERM INT HUP; ontic_n=0
    while sleep "$ontic_tick" && kill -0 $$; do
      ontic_n=$((ontic_n + ontic_tick))
      [ $ontic_n -lt "$ontic_limit" ] || kill -s USR2 $$
      [ "$(wc -c <"$ontic_log")" -gt "$ontic_max" ] || continue
      [ -e "$ontic_log.start" ] || head -c "$ontic_keep" "$ontic_log" >"$ontic_log.start"
      # tail follows a log that grows while it reads, so head sets its size. A
      # full disk refuses the cut, and with ":" in place of true that ends the shell.
      tail -c "$ontic_keep" "$ontic_log" | head -c "$ontic_keep" >"$ontic_log.before"; true >"$ontic_log"
    done
  ) &

  while [ $ontic_why = exit ]; do
    wait $ontic_c; ontic_s=$?
    [ $ontic_why = exit ] || break
    kill -0 $ontic_c || break
  done

  if [ $ontic_why != exit ]; then
    ontic_all=$(tree $ontic_c)          # also what left the group, as agent CLIs do
    kill -s TERM -- "-$ontic_g"
    echo "$ontic_all" | while read -r ontic_p ontic_x ontic_y; do
      [ "${ontic_x:-$ontic_g}" = "$ontic_g" ] || kill -s TERM "$ontic_p"
    done
    ontic_n=0
    while [ $ontic_n -lt "$ontic_grace" ] && [ -n "$(tree "$ontic_all")" ]; do sleep 1; ontic_n=$((ontic_n + 1)); done
    tree "$ontic_all" | while read -r ontic_p ontic_x; do kill -s KILL "$ontic_p"; done
    wait $ontic_c; ontic_s=$?
  elif [ $ontic_s -gt 128 ]; then
    # A signal can end the wait in the moment the command ends. Then a second wait
    # has the real code. It answers 127 when the first one had it.
    wait $ontic_c; ontic_n=$?
    [ $ontic_n -eq 127 ] || ontic_s=$ontic_n
  fi

  ontic_end=$(date +%s) ontic_n=0
  rm -f "$ontic_dir/spare"              # on a full disk a rename needs this room
  until mark "running.$$" "$ontic_why.$ontic_s.$ontic_end" || [ $ontic_n -ge 60 ]; do sleep 10; ontic_n=$((ontic_n + 1)); done
  kill -s TERM -- "-$ontic_g"; sleep "$ontic_last"; kill -s KILL -- "-$ontic_g"   # what it left behind, then this runner
  """

  @doc """
  The program and its arguments that start `run`'s current try in `dir`, for
  `:exec.run/2`. Tests pass their own numbers: `:limit`, `:tick`, `:grace` and
  `:last` in seconds, `:log_bytes` and `:kept_bytes`, and the `:shell`.
  """
  @spec argv(Run.t(), Path.t(), keyword()) :: [String.t()]
  def argv(%Run{} = run, dir, opts \\ []) do
    shell = Keyword.get(opts, :shell, "/bin/sh")

    numbers = [
      Keyword.get(opts, :limit, run.time_limit_minutes * 60),
      Keyword.get(opts, :tick, 5),
      Keyword.get(opts, :grace, Limits.stop_grace_seconds()),
      Keyword.get(opts, :last, 5),
      Keyword.get(opts, :log_bytes, Limits.log_bytes()),
      Keyword.get(opts, :kept_bytes, Limits.log_kept_bytes())
    ]

    [shell, "-c", @launch, shell, @run, dir, Paths.expand_home(run.folder, Paths.home())] ++
      Enum.map(numbers, &to_string/1) ++ command(run.script, Path.join(dir, "script"))
  end

  defp command("#!" <> _rest, path), do: [path]

  defp command(_script, path) do
    if File.exists?("/bin/bash"),
      do: ["/bin/bash", "-e", path],
      else: ["/bin/sh", "-e", path]
  end
end
