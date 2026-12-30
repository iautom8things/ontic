defmodule Ontic.Canary do
  @moduledoc """
  The model-free Claude protocol canary (ontic.harness.claude.req.canary_*;
  04b T6). Claude's stream-json control messages have no published contract
  and Claude updates itself, so the probe checks that the installed binary
  still answers the way the recording does, before a turn breaks.

  `run(:claude)` starts the agent shim with `--print --no-session-persistence`,
  stream-json both ways and `--strict-mcp-config`, writes a `control_request`
  of subtype `initialize`, then one of subtype `mcp_status`, and never a user
  message, so no model runs. It runs under a `CLAUDE_CONFIG_DIR` of its own
  that holds no login, so it needs no profile, runs none of the owner's hooks
  and could not call a model if it tried. The process is gone when it
  returns. The replies are compared with the recording S0b's probe made on
  2.1.337 in the same setup, test/fixtures/claude/canary_reply.jsonl, by
  shape: each reply's subtype and the keys of each response. Values may
  differ and added keys are fine, so a newer Claude that answers the same
  shape matches and reports its version. A recorded key the reply lacks, a
  different subtype is drift, and the result names what differed. A Claude that
  does not start, ends before the replies or gives none in time is
  `:no_answer`, which says nothing about the protocol, and the result names the
  reason. The recording is read when this module compiles and never written.

  Codex has a canary of its own, `Ontic.Harness.Codex.Canary` (stage G1):
  `run(:codex, opts)` runs it, and `harnesses/0` lists both, so each caller
  below probes Claude and Codex. A host that does not run one of them
  (`Ontic.Instances.enabled_harnesses/0`) skips its probe, and `/healthz`
  and the ship read only the probes it runs.

  Three callers: `bin/ontic-ship` runs `ship_check/0` with the new release,
  `/healthz` shows `health_field/0`, and `Ontic.Jobs.ProtocolCanary` runs it nightly.
  `latest/1` never starts a process. This module is also the refresher the
  release runs. It probes at boot, on a binary change or after 24 hours.
  The nightly job updates the same cache. A new binary can offer new models,
  so `store/1` has `Ontic.Harness.Models.Catalog` read them again.

  Options, merged over `config :ontic, Ontic.Canary`: `:executable` (default
  Claude's agent shim, `Ontic.Runtime.Launch.executable/1`), `:home` (the
  probe's `CLAUDE_CONFIG_DIR`, default `canary/claude-home` in Ontic's state
  directory), `:env` (extra environment), `:timeout` (milliseconds for the
  whole probe, default 30 seconds) and `:tick` (the refresher's check
  interval, default 5 minutes).
  """
  use GenServer

  require Logger

  alias Ontic.Runtime.Launch

  @recording Path.expand("../../test/fixtures/claude/canary_reply.jsonl", __DIR__)
  @external_resource @recording

  @records @recording
           |> File.read!()
           |> String.split("\n", trim: true)
           |> Enum.map(&Jason.decode!/1)
  @requests for %{"dir" => "out", "msg" => %{"type" => "control_request"} = msg} <- @records,
                into: %{},
                do: {msg["request_id"], msg["request"]["subtype"]}

  # [{request subtype, reply subtype, sorted response keys}], in request order.
  @shape for %{"dir" => "in", "msg" => %{"type" => "control_response", "response" => r}} <-
               @records,
             Map.has_key?(@requests, r["request_id"]),
             do:
               {Map.fetch!(@requests, r["request_id"]), r["subtype"],
                r |> Map.get("response", %{}) |> Map.keys() |> Enum.sort()}

  @max_age_s 24 * 60 * 60
  @harnesses [:claude, :codex]

  @type result :: %{
          required(:harness) => :claude | :codex,
          required(:status) => :match | :drift | :no_answer,
          required(:version) => String.t() | nil,
          required(:differences) => [String.t()],
          required(:at) => DateTime.t(),
          optional(:binary_identity) => term(),
          optional(:pid) => pos_integer() | nil
        }

  @doc "The recorded shape the probe compares with: request, reply subtype and keys."
  @spec recording() :: [{String.t(), String.t(), [String.t()]}]
  def recording, do: @shape

  @doc "The recording's file."
  @spec recording_path() :: Path.t()
  def recording_path, do: @recording

  @doc "The harnesses with a protocol canary that this host runs."
  @spec harnesses() :: [:claude | :codex]
  def harnesses do
    candidates = if Ontic.Runtime.Profiles.native?(), do: [:codex], else: @harnesses
    Enum.filter(candidates, &Ontic.Instances.harness_enabled?/1)
  end

  ## The probe

  @doc """
  Runs the probe once and returns its result, taken at `now` (default the
  current time). Never raises: a probe that cannot start is `:no_answer`.
  Codex's probe is `Ontic.Harness.Codex.Canary.run/1`.
  """
  @spec run(:claude | :codex, keyword()) :: result()
  def run(harness, opts \\ []) do
    identity = binary_identity(harness, opts, nil)
    harness |> probe_harness(opts) |> Map.put(:binary_identity, identity)
  end

  defp probe_harness(:codex, opts), do: Ontic.Harness.Codex.Canary.run(opts)

  defp probe_harness(:claude, opts) do
    opts = claude_opts(opts)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    timeout = Keyword.get(opts, :timeout, to_timeout(second: 30))

    case probe(opts, timeout) do
      {:ok, replies} ->
        compare(replies) |> Map.put(:at, now)

      {:error, why} ->
        %{harness: :claude, status: :no_answer, version: nil, differences: [why], at: now}
    end
  end

  @doc """
  Compares replies, a map of request subtype to the `response` object of its
  `control_response`, with the recording.
  """
  @spec compare(%{String.t() => map()}) :: map()
  def compare(replies) do
    differences =
      Enum.flat_map(@shape, fn {request, subtype, keys} ->
        case Map.fetch(replies, request) do
          :error ->
            ["#{request} got no reply"]

          {:ok, %{"subtype" => ^subtype} = reply} ->
            have = reply |> response() |> Map.keys()

            case Enum.reject(keys, &(&1 in have)) do
              [] -> []
              missing -> ["#{request} lacks #{Enum.join(missing, ", ")}"]
            end

          {:ok, reply} ->
            ["#{request} answered #{inspect(subtype(reply))}, not #{inspect(subtype)}"]
        end
      end)

    initialize = replies |> Map.get("initialize") |> response()
    version = initialize["claude_code_version"]
    pid = initialize["pid"]

    %{
      harness: :claude,
      status: if(differences == [], do: :match, else: :drift),
      version: if(is_binary(version), do: version),
      differences: differences,
      pid: if(is_integer(pid), do: pid)
    }
  end

  # A reply's response object. A reply that is not an object, or whose
  # response is missing or not an object, has an empty one.
  defp response(%{"response" => %{} = response}), do: response
  defp response(_reply), do: %{}

  defp subtype(%{"subtype" => subtype}), do: subtype
  defp subtype(_reply), do: nil

  defp probe(opts, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout

    with {:ok, exe} <- executable(opts),
         {:ok, env} <- env(opts) do
      cwd = Path.join(Ontic.Paths.state_dir(), "canary")
      _ = File.mkdir_p(cwd)

      argv = [
        exe,
        "--print",
        "--no-session-persistence",
        "--input-format",
        "stream-json",
        "--output-format",
        "stream-json",
        "--verbose",
        "--strict-mcp-config"
      ]

      argv =
        if :clear in env, do: argv ++ ["--settings", ~s({"disableAllHooks":true})], else: argv

      options = [
        :stdin,
        :stdout,
        :stderr,
        :monitor,
        :kill_group,
        {:group, 0},
        {:kill_timeout, 1},
        {:cd, cwd},
        {:env, env}
      ]

      case :exec.run(argv, options) do
        {:ok, pid, os_pid} ->
          try do
            exchange(os_pid, deadline, timeout)
          after
            stop(pid, os_pid)
          end

        {:error, reason} ->
          {:error, "the system did not start it (#{inspect(reason)})"}
      end
    end
  end

  defp executable(opts) do
    case Keyword.fetch(opts, :executable) do
      {:ok, path} ->
        {:ok, path}

      :error ->
        with {:error, _} <- Launch.executable(:claude),
             do: {:error, "no Claude program is set up here"}
    end
  end

  defp env(opts) do
    case opts[:env] do
      [:clear | _] = env -> {:ok, env}
      _ -> legacy_env(opts)
    end
  end

  defp legacy_env(opts) do
    home =
      Keyword.get_lazy(opts, :home, fn ->
        Path.join(Ontic.Paths.state_dir(), "canary/claude-home")
      end)

    _ = File.mkdir_p(home)

    {:ok,
     Ontic.Runtime.ChildEnv.scrub_exec_env([
       {"CLAUDE_CONFIG_DIR", home} | Keyword.get(opts, :env, [])
     ])}
  end

  defp exchange(os_pid, deadline, timeout) do
    Enum.reduce_while(["initialize", "mcp_status"], {:ok, %{}, ""}, fn subtype,
                                                                       {:ok, replies, buffer} ->
      id = "ontic-canary-" <> subtype

      request =
        Jason.encode!(%{
          "type" => "control_request",
          "request_id" => id,
          "request" => %{"subtype" => subtype}
        })

      :exec.send(os_pid, request <> "\n")

      case await(os_pid, id, buffer, deadline, timeout) do
        {:ok, reply, buffer} -> {:cont, {:ok, Map.put(replies, subtype, reply), buffer}}
        {:error, why} -> {:halt, {:error, why}}
      end
    end)
    |> case do
      {:ok, replies, _buffer} -> {:ok, replies}
      {:error, why} -> {:error, why}
    end
  end

  defp await(os_pid, id, buffer, deadline, timeout) do
    case reply_in(buffer, id) do
      {:ok, reply, rest} ->
        {:ok, reply, rest}

      :none ->
        left = max(deadline - System.monotonic_time(:millisecond), 0)

        receive do
          {:stdout, ^os_pid, chunk} ->
            await(os_pid, id, buffer <> chunk, deadline, timeout)

          {:stderr, ^os_pid, _chunk} ->
            await(os_pid, id, buffer, deadline, timeout)

          {:DOWN, ^os_pid, :process, _pid, reason} = down ->
            # Put back for stop/2, which then knows Claude is gone and does
            # not wait for it.
            send(self(), down)
            {:error, "it ended (#{exit_text(reason)}) before it answered"}
        after
          left -> {:error, "no answer within #{div(timeout, 1000)} s"}
        end
    end
  end

  # The first complete line that is the control_response to `id`, and what
  # follows it. Other lines (hooks, system messages) are skipped.
  defp reply_in(buffer, id) do
    case String.split(buffer, "\n", parts: 2) do
      [line, rest] ->
        case Jason.decode(line) do
          {:ok, %{"type" => "control_response", "response" => %{"request_id" => ^id} = reply}} ->
            {:ok, reply, rest}

          _other ->
            reply_in(rest, id)
        end

      [_partial] ->
        :none
    end
  end

  defp exit_text(:normal), do: "status 0"
  defp exit_text({:exit_status, raw}), do: inspect(:exec.status(raw))
  defp exit_text(reason), do: inspect(reason)

  # Closes stdin, waits a moment for Claude to exit, then stops it and waits
  # for its DOWN, so no claude process outlives run/2.
  defp stop(pid, os_pid) do
    _ = :exec.send(os_pid, :eof)

    receive do
      {:DOWN, ^os_pid, :process, ^pid, _reason} -> :ok
    after
      2_000 ->
        Ontic.Ops.Cmd.stop(os_pid)

        receive do
          {:DOWN, ^os_pid, :process, ^pid, _reason} -> :ok
        after
          5_000 -> :ok
        end
    end

    flush(os_pid)
  catch
    _kind, _reason -> :ok
  end

  defp flush(os_pid) do
    receive do
      {stream, ^os_pid, _chunk} when stream in [:stdout, :stderr] -> flush(os_pid)
    after
      0 -> :ok
    end
  end

  ## The cache

  @doc "The last result for `harness`, with the time it was taken, or nil. Starts nothing."
  @spec latest(:claude | :codex) :: result() | nil
  def latest(harness), do: :persistent_term.get({__MODULE__, harness}, nil)

  @doc """
  Caches `result` as the latest for its harness. When its executable is not
  the last result's, the model catalog reads the harness's profiles again
  (ontic.helpers.models_refresh).
  """
  @spec store(result()) :: :ok
  def store(%{harness: harness} = result) do
    previous = latest(harness)
    :persistent_term.put({__MODULE__, harness}, result)
    if replaced?(previous, result), do: Ontic.Harness.Models.Catalog.refresh(harness)
    :ok
  end

  # The first result has nothing to differ from: the catalog reads every
  # profile at boot by itself.
  defp replaced?(%{binary_identity: old}, %{binary_identity: new})
       when not is_nil(old) and not is_nil(new),
       do: old != new

  defp replaced?(_previous, _result), do: false

  @doc """
  Probes when the executable changes or the last result reaches 24 hours.
  Returns the result it ran, or `:fresh`, also while a program that did not
  start the last times is left alone (`Ontic.Harness.Probe.background/4`).
  """
  @spec refresh(:claude | :codex, DateTime.t(), keyword()) :: result() | :fresh
  def refresh(harness, now, opts \\ []) do
    case latest(harness) do
      %{at: %DateTime{} = at, binary_identity: previous}
      when not is_nil(previous) ->
        if DateTime.diff(now, at, :second) >= @max_age_s do
          probe_and_store(harness, now, opts, binary_identity(harness, opts, nil))
        else
          case binary_identity(harness, opts, previous) do
            ^previous -> :fresh
            current -> probe_and_store(harness, now, opts, current)
          end
        end

      _older ->
        probe_and_store(harness, now, opts, binary_identity(harness, opts, nil))
    end
  end

  defp probe_and_store(harness, now, opts, identity) do
    probe = fn -> probe_harness(harness, Keyword.put(opts, :now, now)) end

    with %{} = result <- in_background(harness, opts, probe) do
      result = Map.put(result, :binary_identity, identity)
      store(result)
      result
    end
  end

  defp in_background(harness, opts, probe) do
    opts = if harness == :claude, do: claude_opts(opts), else: opts
    exe = with :error <- Keyword.fetch(opts, :executable), do: Launch.executable(harness)

    with {:ok, exe} <- exe,
         :waiting <- Ontic.Harness.Probe.background(exe, probe, &(&1.status != :no_answer)) do
      :fresh
    else
      {:error, _no_program} -> probe.()
      result -> result
    end
  end

  defp binary_identity(harness, opts, previous) do
    opts = if harness == :claude, do: claude_opts(opts), else: opts

    case Keyword.fetch(opts, :executable) do
      {:ok, path} -> file_identity(path)
      :error -> installed_identity(Launch.executable(harness), previous)
    end
  end

  @doc "What tells the program behind `path` from another one put in its place."
  @spec identity(Path.t()) :: term()
  def identity(path), do: installed_identity({:ok, path}, nil)

  defp claude_opts(opts), do: Keyword.merge(Ontic.Env.get(__MODULE__, []), opts)

  defp installed_identity({:error, _} = error, _previous), do: error

  defp installed_identity({:ok, path}, previous) do
    shim = file_identity(path)

    with true <- Path.basename(Path.dirname(path)) == "agent-shims",
         {_, %{inode: _}} <- shim do
      {shim, resolved_identity(path, shim, previous)}
    else
      _ -> shim
    end
  end

  defp resolved_identity(_path, shim, {shim, {binary, _}}), do: file_identity(binary)
  defp resolved_identity(_path, shim, {shim, nil}), do: nil

  defp resolved_identity(path, _shim, _previous) do
    with {binary, 0} <-
           System.cmd(path, [], env: [{"AGENT_SHIM_RESOLVE", "1"}], stderr_to_stdout: true),
         "/" <> _ = binary <- String.trim(binary) do
      file_identity(binary)
    else
      _ -> nil
    end
  rescue
    ErlangError -> nil
  end

  defp file_identity(path) do
    case File.stat(path, time: :posix) do
      {:ok, stat} -> {path, Map.take(stat, [:inode, :major_device, :size, :mtime, :ctime])}
      {:error, reason} -> {path, reason}
    end
  end

  @doc """
  The ship's check, run by bin/ontic-ship with the new release through
  `bin/ontic eval`: prints `protocol_canary: <field>`, the field `/healthz`
  would show.
  """
  @spec ship_check() :: :ok
  def ship_check do
    System.get_env("SHELL") || System.put_env("SHELL", "/bin/sh")
    {:ok, _apps} = Application.ensure_all_started(:erlexec)
    IO.puts("protocol_canary: " <> read(&ship_probe/1))
  end

  # Release eval starts erlexec alone, without the live account catalog.
  defp ship_probe(:codex) do
    if Ontic.Runtime.Profiles.native?() do
      unless Process.whereis(Ontic.Ops.Disk) do
        {:ok, _} =
          Supervisor.start_link([{Task.Supervisor, name: Ontic.Ops.Disk.Tasks}, Ontic.Ops.Disk],
            strategy: :one_for_one
          )
      end

      case Ontic.Runtime.Executables.candidate() do
        {:ok, exe, _} -> run(:codex, executable: exe)
        _ -> %{status: :no_answer, differences: ["no Codex program is set up here"]}
      end
    else
      run(:codex)
    end
  end

  defp ship_probe(:claude), do: run(:claude)

  @doc """
  What `/healthz` shows: Claude's cached result as `field/1` reads it, with
  Codex's drift added once its probe has run.
  """
  @spec health_field() :: String.t()
  def health_field, do: read(&latest/1)

  # Claude's field with Codex's drift added, each only when this host runs it.
  defp read(result) do
    on = harnesses()
    claude = if :claude in on, do: field(result.(:claude)), else: "ok"
    combined(claude, if(:codex in on, do: result.(:codex)))
  end

  defp combined(claude, %{status: status, differences: diffs}) when status != :match do
    codex = "Codex: " <> Enum.join(diffs, "; ")
    if claude == "ok", do: "degraded: " <> codex, else: claude <> "; " <> codex
  end

  defp combined(claude, _codex), do: claude

  @doc "How `/healthz` reads a result: ok, or degraded naming what differed."
  @spec field(result() | nil) :: String.t()
  def field(%{status: :match}), do: "ok"
  def field(nil), do: "degraded: the first probe has not finished"
  def field(%{differences: diffs}), do: "degraded: " <> Enum.join(diffs, "; ")

  ## The refresher

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl GenServer
  def init(opts) do
    tick =
      Keyword.get(
        opts,
        :tick,
        Keyword.get(Ontic.Env.get(__MODULE__, []), :tick, to_timeout(minute: 5))
      )

    Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.HostCatalog.topic())
    send(self(), :tick)
    {:ok, %{tick: tick}}
  end

  @impl GenServer
  def handle_info(:tick, state) do
    Enum.each(harnesses(), &check/1)
    Process.send_after(self(), :tick, state.tick)
    {:noreply, state}
  end

  # A program that was just found or turned on gets its first probe and its models now.
  def handle_info({:host_catalog, :updated}, state) do
    for harness <- harnesses(), latest(harness) == nil do
      check(harness)
      Ontic.Harness.Models.Catalog.refresh(harness)
    end

    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # A pass settles the card a night left. A failure waits for the nightly job to open one.
  defp check(harness) do
    case refresh(harness, DateTime.utc_now()) do
      :fresh ->
        :ok

      %{status: :match} = result ->
        Task.Supervisor.start_child(Ontic.Harness.Models.Tasks, Ontic.Canary.Card, :keep, [result])

      %{differences: diffs} ->
        Logger.warning(
          "#{Ontic.Harness.label(harness)} protocol canary: " <> Enum.join(diffs, "; ")
        )
    end
  end
end
