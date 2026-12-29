defmodule Ontic.Harness.Models.Refresh do
  @moduledoc """
  The model-free catalog refresher (ontic.helpers.models_refresh). For one
  harness profile it starts the harness under that profile's home, asks for
  its models and stops it, never sending a user message, so no model runs
  and no tokens are spent.

  Claude runs as `Ontic.Canary` runs it (`--print --no-session-persistence`,
  stream-json both ways, `--strict-mcp-config`), plus `--settings
  {"disableAllHooks":true}`: under a real profile home Claude fires its
  SessionStart hooks before any message (test/fixtures/claude/probe_models_work.jsonl),
  and with the setting none fire (probe_models_nohooks.jsonl). Ontic sends
  `initialize` and reads the reply's models. Codex runs `app-server`, gets
  `initialize`, then `model/list` with `includeHidden: false`, following
  `nextCursor`. Antigravity and Grok are captured by their sessions only.

  `Ontic.Harness.Models.Catalog` runs it at boot, every 24 hours, when
  `Ontic.Canary` finds the harness's executable replaced and when the owner
  taps Refresh models in Session info.
  """

  require Logger

  alias Ontic.Harness.{Claude, Codex}
  alias Ontic.Runtime.{Launch, Profiles, HookPlan}

  @timeout to_timeout(second: 30)

  @doc "Every installed Claude and Codex profile this host runs, as `{harness, profile}`."
  @spec pairs() :: [{atom(), String.t()}]
  def pairs do
    for harness <- [:claude, :codex],
        Ontic.Instances.harness_enabled?(harness),
        profile <- Profiles.list(harness),
        Profiles.installed?(harness, profile),
        do: {harness, profile}
  end

  @doc "The argv after the executable for the probe of `harness`."
  @spec argv(atom()) :: [String.t()]
  def argv(:claude) do
    ~w(--print --no-session-persistence --input-format stream-json --output-format stream-json
       --verbose --strict-mcp-config) ++ ["--settings", ~s({"disableAllHooks":true})]
  end

  def argv(:codex), do: ["app-server", "-c", "check_for_update_on_startup=false"]

  @typedoc """
  Why a probe failed. A harness's own error text can hold a credential, so
  a failure carries none of it: a fixed reason, and for a refusal the
  JSON-RPC error's code when it is a small integer.
  """
  @type failure ::
          :session_only
          | :unresolved
          | :not_isolated
          | :not_started
          | :exited
          | :timed_out
          | :raised
          | {:refused, integer() | nil}

  @doc """
  Reads the models `harness` offers on `profile`. Answers `{:ok, entries}`
  or `{:error, failure}`, which `failure_text/1` puts in words. Never raises.
  """
  @spec probe({atom(), String.t()}) :: {:ok, [map()]} | {:error, failure()}
  def probe({harness, profile}) when harness in [:claude, :codex] do
    with {:ok, exe} <- Launch.executable(harness),
         {:ok, home} <- Profiles.fetch(harness, profile) do
      env = Profiles.process_env(harness, home)

      if harness == :codex and Profiles.native_policy?(harness),
        do: native_run(harness, exe, env),
        else: run(harness, [exe | argv(harness)], env)
    else
      {:error, _reason} -> {:error, :unresolved}
    end
  catch
    # A crash report would print the reply or the profile's env.
    _kind, _reason -> {:error, :raised}
  end

  def probe(_pair), do: {:error, :session_only}

  @doc "A failure in words, safe to log."
  @spec failure_text(failure()) :: String.t()
  def failure_text(:session_only), do: "it reports its models from a session only"
  def failure_text(:unresolved), do: "no executable or profile home"
  def failure_text(:not_isolated), do: "could not isolate its MCP servers"
  def failure_text(:not_started), do: "did not start"
  def failure_text(:exited), do: "exited before it listed its models"
  def failure_text(:timed_out), do: "did not list its models in time"
  def failure_text(:raised), do: "the probe crashed"
  def failure_text({:refused, nil}), do: "refused to list its models"
  def failure_text({:refused, code}), do: "refused to list its models (error #{code})"

  @doc false
  def native_probe(exe, env), do: native_run(:native, exe, env)

  defp native_run(harness, exe, env) do
    cwd = Path.join(Ontic.Paths.state_dir(), "models-probe")

    with :ok <- File.mkdir_p(cwd),
         {:ok, flags} <- HookPlan.isolate(exe, env, cwd) do
      run(harness, [exe, "app-server" | HookPlan.argv() ++ flags], env)
    else
      _ -> {:error, :not_isolated}
    end
  end

  @doc "The hooks Codex would run in `cwd` under its own settings and `flags`. No thread starts."
  @spec hooks(Path.t(), list(), Path.t(), [String.t()]) :: {:ok, map()} | {:error, failure()}
  def hooks(exe, env, cwd, flags \\ []),
    do: ask(exe, env, "hooks/list", %{cwds: [cwd]}, flags)

  @doc """
  The settings Codex would use in `cwd` with `flags`, layer by layer, each with the file
  it is from. No thread starts. They can hold secrets, so never log them.
  """
  @spec config(Path.t(), list(), Path.t(), [String.t()]) :: {:ok, map()} | {:error, failure()}
  def config(exe, env, cwd, flags \\ []),
    do: ask(exe, env, "config/read", %{includeLayers: true, cwd: cwd}, flags)

  @doc "What Codex says about its login: the result of its `account/read`. No thread starts."
  @spec account(Path.t(), list()) :: {:ok, map()} | {:error, failure()}
  def account(exe, env), do: ask(exe, env, "account/read", %{refreshToken: false})

  defp ask(exe, env, method, params, flags \\ []),
    do: run({:ask, method, params}, [exe | argv(:codex)] ++ flags, env, to_timeout(second: 8))

  defp run(harness, argv, env, timeout \\ @timeout) do
    cwd = Path.join(Ontic.Paths.state_dir(), "models-probe")
    _ = File.mkdir_p(cwd)

    options = [
      :stdin,
      :stdout,
      :stderr,
      :monitor,
      :kill_group,
      {:group, 0},
      {:kill_timeout, 1},
      {:cd, cwd},
      {:env, Ontic.Runtime.ChildEnv.scrub_exec_env(env)}
    ]

    case :exec.run(argv, options) do
      {:ok, pid, os_pid} ->
        deadline = System.monotonic_time(:millisecond) + timeout

        try do
          exchange(harness, os_pid, deadline)
        after
          stop(pid, os_pid)
        end

      {:error, _reason} ->
        {:error, :not_started}
    end
  end

  defp exchange(:native, pid, deadline) do
    cwd = Path.join(Ontic.Paths.state_dir(), "models-probe")

    rpc = fn id, method, params, buffer ->
      send_line(pid, %{id: id, method: method, params: params})

      await(
        pid,
        buffer,
        deadline,
        &(&1["id"] == id or &1["method"] == "mcpServer/startupStatus/updated")
      )
    end

    params = %{
      ephemeral: true,
      cwd: cwd,
      sandbox: "workspace-write",
      approvalPolicy: "on-request",
      approvalsReviewer: "user"
    }

    with {:ok, %{"result" => %{"userAgent" => _}}, rest} <-
           rpc.(1, "initialize", Codex.initialize_params(), ""),
         :ok <- send_line(pid, %{method: "initialized"}),
         {:ok, %{"result" => account}, rest} <-
           rpc.(2, "account/read", %{"refreshToken" => false}, rest),
         {:ok, %{"result" => hooks}, rest} <- rpc.(3, "hooks/list", %{"cwds" => [cwd]}, rest),
         true <- HookPlan.trusted?(hooks),
         {:ok, %{"result" => thread}, rest} <- rpc.(4, "thread/start", params, rest),
         true <- HookPlan.sandbox?(thread, cwd),
         %{"thread" => %{"id" => id}} <- thread,
         :ok <- probe_inventory(rpc, id, 5, rest, nil, MapSet.new()) do
      {:ok, HookPlan.account(account), true, true}
    else
      _ -> {:error, :native_handshake}
    end
  end

  defp exchange({:ask, method, params}, os_pid, deadline) do
    initialize = %{id: 1, method: "initialize", params: Codex.initialize_params()}

    with :ok <- send_line(os_pid, initialize),
         {:ok, _init, rest} <- await(os_pid, "", deadline, &(&1["id"] == 1)),
         :ok <- send_line(os_pid, %{method: "initialized"}),
         :ok <- send_line(os_pid, %{id: 2, method: method, params: params}),
         {:ok, reply, _rest} <- await(os_pid, rest, deadline, &(&1["id"] == 2)) do
      case reply do
        %{"result" => result} -> {:ok, result}
        other -> {:error, {:refused, error_code(other)}}
      end
    end
  end

  defp exchange(:claude, os_pid, deadline) do
    send_line(os_pid, %{
      "type" => "control_request",
      "request_id" => "ontic-models",
      "request" => %{"subtype" => "initialize"}
    })

    with {:ok, reply, _rest} <- await(os_pid, "", deadline, &claude_reply?/1) do
      {:ok, Claude.model_entries(get_in(reply, ["response", "response", "models"]))}
    end
  end

  defp exchange(:codex, os_pid, deadline) do
    send_line(os_pid, %{
      "id" => 1,
      "method" => "initialize",
      "params" => Codex.initialize_params()
    })

    with {:ok, _init, rest} <- await(os_pid, "", deadline, &(&1["id"] == 1)) do
      send_line(os_pid, %{"method" => "initialized"})
      codex_pages(os_pid, rest, deadline, nil, 2, [])
    end
  end

  defp probe_inventory(rpc, thread, id, rest, cursor, seen) do
    params = %{"threadId" => thread, "cursor" => cursor}

    with {:ok, %{"result" => %{"data" => entries} = result}, rest} <-
           rpc.(id, "mcpServerStatus/list", params, rest),
         true <-
           is_list(entries) and Enum.all?(entries, &match?(%{"runtimeStatus" => "disabled"}, &1)) do
      case result["nextCursor"] do
        nil ->
          :ok

        next when is_binary(next) and next != "" ->
          if MapSet.member?(seen, next),
            do: :error,
            else: probe_inventory(rpc, thread, id + 1, rest, next, MapSet.put(seen, next))

        _ ->
          :error
      end
    else
      _ -> :error
    end
  end

  defp codex_pages(os_pid, buffer, deadline, cursor, id, acc) do
    send_line(os_pid, %{
      "id" => id,
      "method" => "model/list",
      "params" => Codex.models_params(cursor)
    })

    case await(os_pid, buffer, deadline, &(&1["id"] == id)) do
      {:ok, %{"result" => %{"data" => data} = result}, rest} ->
        acc = acc ++ List.wrap(data)

        case result["nextCursor"] do
          next when is_binary(next) and next != "" ->
            codex_pages(os_pid, rest, deadline, next, id + 1, acc)

          _ ->
            {:ok, Codex.model_entries(acc)}
        end

      {:ok, other, _rest} ->
        {:error, {:refused, error_code(other)}}

      error ->
        error
    end
  end

  defp error_code(%{"error" => %{"code" => code}}) when code in -99_999..99_999, do: code
  defp error_code(_reply), do: nil

  defp claude_reply?(%{"type" => "control_response", "response" => %{"request_id" => id}}),
    do: id == "ontic-models"

  defp claude_reply?(_msg), do: false

  defp send_line(os_pid, msg), do: :exec.send(os_pid, Jason.encode!(msg) <> "\n")

  defp await(os_pid, buffer, deadline, match?) do
    case reply_in(buffer, match?) do
      {:ok, reply, rest} ->
        {:ok, reply, rest}

      :none ->
        left = max(deadline - System.monotonic_time(:millisecond), 0)

        receive do
          {:stdout, ^os_pid, chunk} ->
            await(os_pid, buffer <> chunk, deadline, match?)

          {:stderr, ^os_pid, _chunk} ->
            await(os_pid, buffer, deadline, match?)

          {:DOWN, ^os_pid, :process, _pid, _reason} = down ->
            send(self(), down)
            {:error, :exited}
        after
          left -> {:error, :timed_out}
        end
    end
  end

  defp reply_in(buffer, match?) do
    case String.split(buffer, "\n", parts: 2) do
      [line, rest] ->
        case Jason.decode(line) do
          {:ok, %{} = msg} -> if match?.(msg), do: {:ok, msg, rest}, else: reply_in(rest, match?)
          _ -> reply_in(rest, match?)
        end

      [_partial] ->
        :none
    end
  end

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
      {:stdout, ^os_pid, _} -> flush(os_pid)
      {:stderr, ^os_pid, _} -> flush(os_pid)
    after
      0 -> :ok
    end
  end
end
