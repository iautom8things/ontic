defmodule Ontic.Ops.Health do
  @moduledoc """
  What GET /healthz on the agent endpoint reports (ontic.deploy.req.healthz_fields)
  and the verdict a deploy hangs on (ontic.deploy.req.healthz_verdict).

  Every field reads "ok", "fail: <why>", "degraded: <why>" or "not installed",
  except `sha` (from the release's share/release.json), `pid` (the BEAM's OS
  pid, which bin/ontic-ship's job compares with the pid launchctl reports) and
  `acceptance_running`.

    * `database`, `pending_migrations`, `oban` and `look_cache` gate the
      answer: 200 only when none of them fails, otherwise 503 with each failing
      field named in `failing`.
    * `shims`, `secret_scan`, `mcpd`, `protocol_canary` and `file_server`
      read "degraded" at worst and never change the status
      (ontic.decision.friction_floor). `file_server` reads what
      `Ontic.Ops.FileServerWatch` last saw of the VM's file server, and "not
      installed" where no watch runs, as in tests.
    * On a SQLite build `database` also fails once a check of the writer has
      waited a minute for its turn (ontic.platform.sqlite_writer_health). The
      minute runs from the first report that found the writer busy, so a single
      report never sees a stuck one. The check takes a turn like any write
      and changes nothing.
    * A field reads "not installed" until config opts it in, and never fails
      the status. `acceptance_running` reads true while an acceptance run is
      running and false once none is (`Ontic.Evals.running?/0`), "degraded"
      when it cannot tell, and never changes the status
      (ontic.deploy.req.healthz_reports_acceptance). `look_cache`,
      `secret_scan`, `protocol_canary` and `acceptance_running` read "not
      installed" unless config opts them in. The release sets them to `:auto`
      (config/runtime.exs):
      `look_cache` probes `Ontic.Look.Cache.loaded?/0`, `secret_scan` runs
      secret-scan once `Ontic.Secrets` exists, and `protocol_canary` reads
      the cached results of the Claude and Codex protocol canaries
      (`Ontic.Canary.health_field/0`, refreshed hourly by its own process), so
      answering starts no harness. Tests and dev set none of them.

  Answering never starts a harness. Each shim runs with `AGENT_SHIM_RESOLVE=1`,
  which prints the binary it would exec and exits.

  A release built for the rollback drill (`"drill": true` in
  share/release.json) answers 503 with `drill` failing, so the ship job rolls
  it back.

  Options, from `config :ontic, Ontic.Ops.Health` (config/runtime.exs):

    * `:shims` - agent shim paths (none: "not installed")
    * `:mcpd_url` - mcpd's /healthz URL (none: "not installed")
    * `:secret_scan` - the secret-scan command, or `:auto` for "secret-scan"
      once `Ontic.Secrets` exists (none: "not installed")
    * `:look_cache` - a zero-arity function answering whether the look cache
      is loaded, or `:auto` for `Ontic.Look.Cache.loaded?/0` once it exists
      (none: "not installed")
    * `:protocol_canary` - `:auto` for the canary's cached result (none:
      "not installed")
    * `:acceptance_running` - `:auto` for `Ontic.Evals.running?/0` (none:
      "not installed")
    * `:release_root` - the release directory, by default `$RELEASE_ROOT`
    * `:timeout` - milliseconds each field gets, 3000 by default.
    * `:writer_wait` - milliseconds a write may wait for its turn, a minute by
      default.

  Every field runs in its own task, in parallel, under one shared deadline,
  so the fields hold an answer at most `deadline_ms/1` however many of them
  hang, and a field that raises or exits reads as failing instead of taking
  the answer down. A field with no answer by the deadline, a stuck process or
  a database outage behind it, reads "fail: no answer within <timeout> ms"
  when it gates the status and "degraded: ..." otherwise.

  The report as a whole runs in a task under `Ontic.Ops.Health.Tasks`, which
  no request is linked to. When it has no answer within `deadline_ms/1`
  plus half a second, whatever holds it, /healthz answers 503 with `health`
  failing, a `health` field that says the report did not finish, the pid
  and sha "unknown". So /healthz always answers, and names what did not.

  A field or report that misses its deadline is killed, without waiting for
  its exit, after one warning line that names it and where it was stuck:
  function names and arities from its current stacktrace, never arguments.
  Otherwise /healthz logs nothing.
  """

  alias Ontic.Ops.Cmd
  alias Ontic.Repo

  require Logger

  @gates [:database, :pending_migrations, :oban, :look_cache]
  @not_installed "not installed"
  @look_cache Ontic.Look.Cache
  @secrets Ontic.Secrets
  @grace 1_000
  # How long the report may take past the fields' deadline to answer.
  @finish 500
  @tasks Ontic.Ops.Health.Tasks
  @probe_ttl to_timeout(second: 5)
  @boot_history_file "boot_history.json"
  @restart_storm_threshold 3
  @restart_storm_window_seconds 600
  @boot_history_seconds 3_600
  @max_boot_history 200

  @type report :: {200 | 503, map()}

  @doc """
  The /healthz answer: the HTTP status and the JSON body. It arrives within
  `deadline_ms/1` plus half a second, whatever any part of the report does.
  """
  @spec report(keyword()) :: report()
  def report(opts \\ Ontic.Env.get(__MODULE__, [])) do
    limit = deadline_ms(opts) + @finish
    task = Task.Supervisor.async_nolink(@tasks, fn -> fields(opts) end)

    case Task.yield(task, limit) || give_up(:health, task, limit) do
      {:ok, report} -> report
      _none -> unfinished(limit)
    end
  end

  defp unfinished(limit) do
    {503,
     %{
       status: "fail",
       failing: [:health],
       health: "fail: the report did not finish within #{limit} ms",
       sha: "unknown",
       pid: String.to_integer(System.pid())
     }}
  end

  defp fields(opts) do
    timeout = Keyword.get(opts, :timeout, 3_000)
    deadline = System.monotonic_time(:millisecond) + deadline_ms(opts)
    release = release(opts)

    fields =
      [
        database: fn -> database(opts) end,
        pending_migrations: &pending_migrations/0,
        oban: &oban/0,
        look_cache: fn -> look_cache(opts) end,
        protocol_canary: fn -> protocol_canary(opts) end,
        acceptance_running: fn -> acceptance_running(opts) end,
        shims: fn -> shims(on_shims(opts), timeout) end,
        secret_scan: fn -> secret_scan(secret_scan_command(opts), timeout) end,
        mcpd: fn -> mcpd(Keyword.get(opts, :mcpd_url), timeout) end,
        file_server: fn -> Ontic.Ops.FileServerWatch.health_field() end,
        restart_storm: fn -> restart_storm_status(opts) end
      ]
      |> Enum.map(fn {field, probe} -> {field, Task.async(fn -> guarded(field, probe) end)} end)
      |> await_all(deadline, timeout)

    failing =
      Enum.filter(@gates, &failing?(Map.fetch!(fields, &1))) ++
        if release["drill"] == true, do: [:drill], else: []

    body =
      Map.merge(fields, %{
        status: if(failing == [], do: "ok", else: "fail"),
        failing: failing,
        sha: release["sha"] || "unknown",
        pid: String.to_integer(System.pid()),
        recovery_ready: safe_recovery_ready(),
        watches_ready: safe_watches_ready()
      })

    body =
      if Ontic.Instances.starter?() do
        Ontic.HostCatalog.ensure_fresh()
        snapshot = Ontic.HostCatalog.snapshot()

        if Ontic.Runtime.Profiles.native?() do
          report = snapshot.readiness || %{ready: false}
          Map.put(body, :readiness, Ontic.Runtime.Profiles.Native.public(report))
        else
          Map.put(body, :readiness, Map.get(snapshot, :registry_readiness, %{harnesses: %{}}))
        end
      else
        body
      end

    {if(failing == [], do: 200, else: 503), body}
  end

  @doc """
  The longest the fields hold a /healthz answer, in milliseconds: the
  per-field timeout plus a grace for a probe to report its own timeout.
  bin/ontic-ship's curls of /healthz wait well past this.
  """
  @spec deadline_ms(keyword()) :: pos_integer()
  def deadline_ms(opts \\ []), do: Keyword.get(opts, :timeout, 3_000) + @grace

  defp failing?("fail" <> _), do: true
  defp failing?(_value), do: false

  # A field that raises or exits fails, or degrades, alone.
  defp guarded(field, probe) do
    probe.()
  rescue
    error -> broken(field, Exception.message(error))
  catch
    :exit, reason -> broken(field, Exception.format_exit(reason))
  end

  defp broken(field, why) when field in @gates, do: "fail: " <> why
  defp broken(_field, why), do: "degraded: " <> why

  # Read raw, past the VM's file server: a File call stuck anywhere in the VM
  # holds every File call queued behind it, and this read would wait too.
  @doc false
  def release(opts) do
    with root when is_binary(root) <-
           Keyword.get_lazy(opts, :release_root, fn -> System.get_env("RELEASE_ROOT") end),
         {:ok, json} <- :file.read_file(Path.join(root, "share/release.json"), [:raw]),
         {:ok, %{} = release} <- Jason.decode(json) do
      release
    else
      nil -> %{"sha" => "dev"}
      _ -> %{}
    end
  end

  defp database(opts) do
    case Repo.query("SELECT 1", [], timeout: 2_000, log: false) do
      {:ok, _result} -> writer(opts)
      {:error, error} -> "fail: " <> Exception.message(error)
    end
  end

  if Application.compile_env(:ontic, :db, :postgres) == :sqlite do
    @writer_wait to_timeout(minute: 1)
    @turn Module.concat(__MODULE__, WriterTurn)

    # One process at a time waits for the writer, over many reports if need be, so
    # its age is how long no write has had a turn. A free writer ends it at once.
    defp writer(opts) do
      limit = Keyword.get(opts, :writer_wait, @writer_wait)

      pid =
        with nil <- Process.whereis(@turn) do
          {:ok, pid} = Task.Supervisor.start_child(@tasks, &take_turn/0)
          pid
        end

      ref = Process.monitor(pid)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> "ok"
      after
        min(limit, 1_000) ->
          waited = System.monotonic_time(:millisecond) - started(pid)
          Process.demonitor(ref, [:flush])

          if waited < limit,
            do: "ok",
            else: "fail: no write has had its turn for #{div(waited, 1_000)} s"
      end
    end

    defp started(pid) do
      with {:dictionary, dictionary} <- Process.info(pid, :dictionary),
           {:started, at} <- List.keyfind(dictionary, :started, 0) do
        at
      else
        _just_ended -> System.monotonic_time(:millisecond)
      end
    end

    defp take_turn do
      Process.put(:started, System.monotonic_time(:millisecond))
      Process.register(self(), @turn)
      wait_for_turn()
    rescue
      # Another report started one first.
      ArgumentError -> :ok
    end

    defp wait_for_turn do
      {:ok, :ok} = Repo.transaction(fn -> :ok end, log: false)
    rescue
      _error in [DBConnection.ConnectionError, Exqlite.Error] ->
        receive do
        after
          1_000 -> wait_for_turn()
        end
    end
  else
    defp writer(_opts), do: "ok"
  end

  defp pending_migrations do
    on_disk =
      Repo
      |> Ecto.Migrator.migrations_path()
      |> File.ls!()
      |> Enum.flat_map(fn file ->
        case Integer.parse(file) do
          {version, "_" <> _rest} -> [version]
          _ -> []
        end
      end)

    case Repo.query("SELECT version FROM schema_migrations", [], timeout: 2_000, log: false) do
      {:ok, %{rows: rows}} ->
        case Enum.sort(on_disk -- List.flatten(rows)) do
          [] -> "ok"
          pending -> "fail: #{Enum.join(pending, ", ")} not run"
        end

      {:error, error} ->
        "fail: " <> Exception.message(error)
    end
  end

  defp oban do
    if is_pid(Oban.whereis(Oban)), do: "ok", else: "fail: Oban is not running"
  end

  defp look_cache(opts) do
    case look_cache_probe(opts) do
      nil -> @not_installed
      loaded? -> if loaded?.(), do: "ok", else: "fail: the look cache is not loaded"
    end
  end

  defp look_cache_probe(opts) do
    case Keyword.get(opts, :look_cache) do
      :auto -> exported(@look_cache, :loaded?)
      loaded? -> loaded?
    end
  end

  defp protocol_canary(opts) do
    case Keyword.get(opts, :protocol_canary) do
      :auto -> Ontic.Canary.health_field()
      _off -> @not_installed
    end
  end

  defp acceptance_running(opts) do
    case Keyword.get(opts, :acceptance_running) do
      :auto -> Ontic.Evals.running?()
      _off -> @not_installed
    end
  end

  defp secret_scan_command(opts) do
    case Keyword.get(opts, :secret_scan) do
      :auto -> if Code.ensure_loaded?(@secrets), do: "secret-scan"
      command -> command
    end
  end

  defp secret_scan(:builtin, _timeout) do
    if Ontic.Secrets.Builtin.self_test() == :ok,
      do: "ok",
      else: "degraded: built-in screening failed"
  end

  defp secret_scan(nil, _timeout), do: @not_installed

  defp secret_scan(command, timeout) do
    cached_probe(:secret_scan, {command, timeout}, fn ->
      case run_probe(command, ["status"], timeout: timeout) do
        {:ok, {_output, 0}} -> "ok"
        {:ok, {_output, status}} -> "degraded: secret-scan status exited #{inspect(status)}"
        {:error, :timeout} -> "degraded: no answer within #{timeout} ms"
        {:error, _reason} -> "degraded: #{command} is not runnable"
      end
    end)
  end

  # A shim of a program that is off or not installed has nothing to resolve.
  defp on_shims(opts) do
    names = %{"claude" => :claude, "codex" => :codex, "agy" => :antigravity}
    on = Ontic.Instances.enabled_harnesses()
    Enum.reject(opts[:shims] || [], &(names[Path.basename(&1)] not in [nil | on]))
  end

  defp shims([], _timeout), do: @not_installed

  defp shims(paths, timeout) do
    cached_probe(:shims, {paths, timeout}, fn ->
      paths
      |> Task.async_stream(&resolves?(&1, timeout),
        timeout: timeout + 250,
        on_timeout: :kill_task
      )
      |> Enum.zip(paths)
      |> Enum.reject(&match?({{:ok, true}, _path}, &1))
      |> Enum.map(fn {_result, path} -> Path.basename(path) end)
      |> case do
        [] -> "ok"
        broken -> "degraded: #{Enum.join(broken, ", ")} does not resolve"
      end
    end)
  end

  defp resolves?(shim, timeout) do
    case run_probe(shim, [], timeout: timeout, env: [{"AGENT_SHIM_RESOLVE", "1"}]) do
      {:ok, {output, 0}} -> String.trim(output) != ""
      _result -> false
    end
  end

  defp run_probe(command, args, opts) do
    case System.find_executable(command) do
      nil -> {:error, :enoent}
      path -> Cmd.run_group(path, args, Keyword.put(opts, :retry_sighup?, true))
    end
  end

  # One slot per field. An unchanged result renews its expiry without replacing
  # a persistent term, which would trigger a global garbage collection.
  defp cached_probe(field, config, probe) do
    key = {__MODULE__, field}

    case fresh_probe(key, config) do
      {:ok, result} -> result
      :stale -> :global.trans({key, self()}, fn -> refresh_probe(key, config, probe) end)
    end
  end

  defp fresh_probe(key, config) do
    with {^config, result, expiry} <- :persistent_term.get(key, nil),
         true <- :atomics.get(expiry, 1) > System.monotonic_time(:millisecond) do
      {:ok, result}
    else
      _stale -> :stale
    end
  end

  defp refresh_probe(key, config, probe) do
    case fresh_probe(key, config) do
      {:ok, result} ->
        result

      :stale ->
        result = probe.()
        expires_at = System.monotonic_time(:millisecond) + @probe_ttl

        case :persistent_term.get(key, nil) do
          {^config, ^result, expiry} ->
            :atomics.put(expiry, 1, expires_at)

          _old ->
            expiry = :atomics.new(1, [])
            :atomics.put(expiry, 1, expires_at)
            :persistent_term.put(key, {config, result, expiry})
        end

        result
    end
  end

  defp mcpd(nil, _timeout), do: @not_installed

  defp mcpd(url, timeout) do
    options =
      Keyword.merge(Ontic.Env.get(:req_options, []),
        retry: false,
        receive_timeout: timeout
      )

    case Req.get(url, options) do
      {:ok, %{status: 200}} -> "ok"
      {:ok, %{status: status}} -> "degraded: mcpd answered #{status}"
      {:error, error} -> "degraded: mcpd is unreachable (#{Exception.message(error)})"
    end
  rescue
    error -> "degraded: mcpd is unreachable (#{Exception.message(error)})"
  end

  # Every field waits on the same deadline, so hanging fields do not add up.
  defp await_all(probes, deadline, timeout) do
    {fields, tasks} = Enum.unzip(probes)
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    tasks
    |> Task.yield_many(timeout: left)
    |> Enum.zip_with(fields, fn {task, result}, field ->
      case result || give_up(field, task, timeout) do
        {:ok, value} -> {field, value}
        _none -> {field, broken(field, "no answer within #{timeout} ms")}
      end
    end)
    |> Map.new()
  end

  # Logs where the task is stuck, then kills it without waiting for its exit.
  # Task.ignore/1 unlinks first, so the kill does not reach the caller, and
  # returns the reply if one came in meanwhile.
  defp give_up(field, %Task{pid: pid} = task, ms) do
    Logger.warning("/healthz #{field} had no answer within #{ms} ms; killing it at #{where(pid)}")
    result = Task.ignore(task)
    Process.exit(pid, :kill)
    result
  end

  @doc """
  Where a process is: its current stacktrace as function names and
  arities, innermost first, never arguments, which could carry a secret.
  """
  @spec where(pid()) :: String.t()
  def where(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} -> Enum.map_join(stack, " < ", &frame/1)
      nil -> "its exit, which came first"
    end
  end

  # Names and arities only: an argument could carry a secret.
  defp frame({module, function, args, _location}) when is_list(args),
    do: Exception.format_mfa(module, function, length(args))

  defp frame({module, function, arity, _location}),
    do: Exception.format_mfa(module, function, arity)

  @doc """
  Records this BEAM boot in `<state_dir>/boot_history.json` (deduplicated by
  `boot_id`) and detects restart storms (>= #{@restart_storm_threshold} boots
  within #{div(@restart_storm_window_seconds, 60)} minutes, all on the build
  that ran before them).

  A deploy, an update and a rollback each start another build. While one of them
  lies in the window there is no storm, also when the new build fails and
  starts again, because the program that switched it checks it and says so. A
  development server has no build and never makes a storm.

  When the threshold is reached, logs a loud `Logger.error` and emits
  `[:ontic, :ops, :restart_storm]` telemetry.
  """
  @spec record_boot(keyword()) ::
          {:ok | :storm,
           %{count: non_neg_integer(), window_seconds: pos_integer(), threshold: pos_integer()}}
  def record_boot(opts \\ []) do
    state_dir = Keyword.get_lazy(opts, :state_dir, &Ontic.Paths.state_dir/0)
    now = unix_seconds(Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end))
    boot_id = Keyword.get_lazy(opts, :boot_id, &safe_boot_id/0)
    threshold = Keyword.get(opts, :threshold, @restart_storm_threshold)
    window = Keyword.get(opts, :window_seconds, @restart_storm_window_seconds)

    path = Path.join(state_dir, @boot_history_file)
    existing = read_boot_history(path)

    boot = %{
      "at" => now,
      "boot_id" => boot_id,
      "pid" => String.to_integer(System.pid()),
      "build" => Keyword.get_lazy(opts, :build, fn -> build(opts) end)
    }

    # The last boot before the kept hour stays, since it says which build ran before.
    {old, kept} =
      existing
      |> Enum.reject(&(&1["boot_id"] == boot_id))
      |> Kernel.++([boot])
      |> Enum.sort_by(& &1["at"])
      |> Enum.split_while(&(&1["at"] < now - max(window * 2, @boot_history_seconds)))

    updated = Enum.take(Enum.take(old, -1) ++ kept, -@max_boot_history)
    count = updated |> storm_starts(now, window) |> length()

    # A storm the owner knows of stays told while it goes on.
    updated =
      if count >= threshold and Enum.any?(kept, & &1["told"]),
        do: mark_told(updated),
        else: updated

    write_boot_history(state_dir, path, updated)
    info = %{count: count, window_seconds: window, threshold: threshold}

    if count >= threshold do
      Logger.error(
        "Restart storm detected: Ontic restarted #{count} times within #{format_window(window)} " <>
          "(threshold: #{threshold}). Check launchd jobs and logs."
      )

      :telemetry.execute(
        [:ontic, :ops, :restart_storm],
        %{restarts: count, window_seconds: window},
        %{threshold: threshold, boot_id: boot_id}
      )

      {:storm, info}
    else
      {:ok, info}
    end
  end

  @doc """
  Health field for recent restart frequency, read raw past the VM file server
  and logging nothing on polls.
  """
  @spec restart_storm_status(keyword()) :: String.t()
  def restart_storm_status(opts \\ []) do
    state_dir = Keyword.get_lazy(opts, :state_dir, &Ontic.Paths.state_dir/0)
    now = unix_seconds(Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end))
    threshold = Keyword.get(opts, :restart_storm_threshold, @restart_storm_threshold)
    window = Keyword.get(opts, :restart_storm_window_seconds, @restart_storm_window_seconds)

    path = Path.join(state_dir, @boot_history_file)
    count = path |> read_boot_history() |> storm_starts(now, window) |> length()

    if count >= threshold do
      "degraded: restart storm (#{count} restarts in #{format_window(window)})"
    else
      "ok"
    end
  end

  @doc "When the boots of a restart storm were, while the owner was not told of it; else nil."
  @spec untold_storm(keyword()) :: [DateTime.t()] | nil
  def untold_storm(opts \\ []) do
    {path, now} = history(opts)
    entries = read_boot_history(path)
    starts = storm_starts(entries, now, @restart_storm_window_seconds)
    told? = Enum.any?(entries, &(&1["told"] == true and &1["at"] >= now - @boot_history_seconds))

    if length(starts) >= @restart_storm_threshold and not told?,
      do: Enum.map(starts, &DateTime.from_unix!(&1["at"]))
  end

  @doc "Notes that the owner was told of the storm that this boot belongs to."
  @spec storm_told(keyword()) :: :ok
  def storm_told(opts \\ []) do
    {path, _now} = history(opts)
    write_boot_history(Path.dirname(path), path, path |> read_boot_history() |> mark_told())
  end

  @doc "How often Ontic started in the last hour, updates included."
  @spec starts_last_hour(keyword()) :: non_neg_integer()
  def starts_last_hour(opts \\ []) do
    {path, now} = history(opts)
    path |> read_boot_history() |> recent_boots(now, @boot_history_seconds) |> length()
  end

  defp history(opts) do
    dir = Keyword.get_lazy(opts, :state_dir, &Ontic.Paths.state_dir/0)

    {Path.join(dir, @boot_history_file),
     unix_seconds(Keyword.get_lazy(opts, :now, fn -> System.os_time(:second) end))}
  end

  defp mark_told([]), do: []
  defp mark_told(entries), do: List.update_at(entries, -1, &Map.put(&1, "told", true))

  # Which build runs: another one after each deploy, update and rollback.
  defp build(opts) do
    case release(opts) do
      %{"sha" => sha} = release when sha != "dev" -> "#{sha} #{release["built_at"]}"
      _development -> nil
    end
  end

  defp safe_recovery_ready do
    Ontic.Runtime.Recovery.ready?() == true
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp safe_watches_ready do
    Ontic.Watches.ready?() == true
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp safe_boot_id do
    Ontic.Application.boot_id()
  rescue
    _ -> "boot-#{System.pid()}"
  catch
    :exit, _ -> "boot-#{System.pid()}"
  end

  defp unix_seconds(%DateTime{} = dt), do: DateTime.to_unix(dt, :second)
  defp unix_seconds(sec) when is_integer(sec), do: sec

  defp read_boot_history(path) do
    with {:ok, bytes} <- :file.read_file(path, [:raw]),
         {:ok, list} when is_list(list) <- Jason.decode(bytes) do
      Enum.filter(list, fn
        %{"at" => at, "boot_id" => id} when is_integer(at) and is_binary(id) -> true
        _ -> false
      end)
    else
      _ -> []
    end
  end

  defp write_boot_history(state_dir, path, entries) do
    with :ok <- File.mkdir_p(state_dir),
         tmp =
           Path.join(
             state_dir,
             ".#{@boot_history_file}.tmp.#{System.unique_integer([:positive])}"
           ),
         :ok <- :file.write_file(tmp, Jason.encode!(entries) <> "\n", [:raw]),
         :ok <- File.chmod(tmp, 0o600),
         :ok <- :prim_file.rename(tmp, path) do
      :ok
    else
      _ -> :ok
    end
  rescue
    _ -> :ok
  end

  defp recent_boots(entries, now, window) do
    entries
    |> Enum.filter(fn %{"at" => at} -> at >= now - window and at <= now + 60 end)
    |> Enum.uniq_by(& &1["boot_id"])
  end

  # The boots in the window when each one, and the last one before them, ran one build.
  # Without a boot before them nothing says that the first was no update.
  defp storm_starts(entries, now, window) do
    recent = recent_boots(entries, now, window)
    before = entries |> Enum.filter(&(&1["at"] < now - window)) |> List.last()

    case Enum.uniq_by([before | recent], &(&1 && &1["build"])) do
      [%{"build" => build}] when is_binary(build) -> recent
      _another_build_or_none -> []
    end
  end

  defp format_window(seconds) when rem(seconds, 60) == 0, do: "#{div(seconds, 60)}m"
  defp format_window(seconds), do: "#{seconds}s"

  # A function the stage that owns a field adds; nil until it exists. The
  # module comes in as an argument so the compiler does not look for it.
  defp exported(module, function) do
    if Code.ensure_loaded?(module) and function_exported?(module, function, 0),
      do: fn -> apply(module, function, []) end
  end
end
