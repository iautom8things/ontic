defmodule Ontic.Harness.ACP.Canary do
  @moduledoc """
  The model-free protocol canary for an ACP harness
  (ontic.harness.acp.req.canary_model_free; 04b T22). It starts the harness,
  writes exactly one request, `initialize`, reads its reply and stops the
  process, so no session opens and no model runs. The reply is compared with
  the harness's recorded one: a different protocolVersion, or a capability
  the recording advertises and the reply lacks, is drift and names itself.
  A capability the reply adds is listed under `added` and is not drift, so
  a newer agent that still answers the way Ontic relies on matches, as the
  Claude canary treats added keys.

  `nightly/2` runs it and, on drift, opens one `protocol_drift` pending
  item naming the harness unless one for it is still open. It never touches
  the recording.
  """

  alias Ontic.{Ledger, Pending}
  alias Ontic.Harness.ACP

  @type result :: %{
          harness: atom(),
          status: :match | :drift | :no_answer,
          version: String.t() | nil,
          differences: [String.t()],
          added: [String.t()],
          at: DateTime.t()
        }

  @doc """
  Runs the canary once for `harness`. Options: `:executable` and `:argv`
  (what to start), `:recording` (the recorded initialize result), `:env`,
  `:cwd` (default `canary` in Ontic's state directory), `:timeout` (ms,
  default 30 seconds) and `:now`. Never raises: a harness that cannot start
  or does not answer is `:no_answer`, and one that answers `initialize` with an
  error is drift.
  """
  @spec run(atom(), keyword()) :: result()
  def run(harness, opts) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    recording = Keyword.fetch!(opts, :recording)

    case probe(opts) do
      {:ok, reply} ->
        diffs = compare(reply, recording)

        %{
          harness: harness,
          status: if(diffs == [], do: :match, else: :drift),
          version: get_in(reply, ["agentInfo", "version"]),
          differences: diffs,
          added: capabilities(reply) -- capabilities(recording),
          at: now
        }

      {tag, why} ->
        status = if tag == :refused, do: :drift, else: :no_answer
        %{harness: harness, status: status, version: nil, differences: [why], added: [], at: now}
    end
  end

  @doc """
  The drift between an initialize result and the recorded one: a different
  protocolVersion, and each recorded capability the result lacks.
  """
  @spec compare(map(), map()) :: [String.t()]
  def compare(reply, recording) do
    version =
      if reply["protocolVersion"] == recording["protocolVersion"],
        do: [],
        else: [
          "protocolVersion #{inspect(reply["protocolVersion"])}, recorded #{inspect(recording["protocolVersion"])}"
        ]

    version ++ Enum.map(capabilities(recording) -- capabilities(reply), &"lacks #{&1}")
  end

  @doc "The capabilities an initialize result advertises, as sorted dotted paths."
  @spec capabilities(map()) :: [String.t()]
  def capabilities(result),
    do: result |> Map.get("agentCapabilities", %{}) |> paths("") |> Enum.sort()

  defp paths(map, prefix) when is_map(map) do
    Enum.flat_map(map, fn {key, value} ->
      path = prefix <> to_string(key)

      cond do
        value == %{} or value == true -> [path]
        is_map(value) -> paths(value, path <> ".")
        value in [false, nil] -> []
        true -> [path]
      end
    end)
  end

  @doc """
  The nightly run: the canary for `harness` through `canary` (a zero-arity
  function returning a result), cached as the harness's latest, and one
  `protocol_drift` item on drift while none for the harness is open.
  """
  @spec nightly(atom(), (-> result())) :: result()
  def nightly(harness, canary) do
    result = canary.()
    :persistent_term.put({__MODULE__, harness}, result)
    if result.status != :match, do: drift_item(result)
    result
  end

  @doc "The latest result for `harness` in this node, or nil. Starts nothing."
  @spec latest(atom()) :: result() | nil
  def latest(harness), do: :persistent_term.get({__MODULE__, harness}, nil)

  defp drift_item(%{harness: harness} = drift) do
    name = to_string(harness)

    if Pending.open_for(:protocol_drift, "harness", name) == [] do
      label = Ontic.Harness.label(harness)
      version = drift.version || "unknown"
      actor = {:system, :protocol_canary}

      summary =
        "#{label} #{version} changed how it talks to Ontic, so #{label} sessions may fail " <>
          "until Ontic is updated for it. Changes: " <> Enum.join(drift.differences, "; ") <> "."

      {:ok, _} =
        Ledger.transact(actor, "#{label}'s protocol drifted", fn _change ->
          {:ok,
           Pending.open!(actor, %{
             kind: :protocol_drift,
             summary: summary,
             refs: %{"harness" => name, "version" => version, "differences" => drift.differences}
           })}
        end)
    end

    :ok
  end

  ## The probe

  @doc "Whether Grok's default account is signed in. Opens no interactive login."
  @spec signed_in?(Path.t(), list()) :: boolean()
  def signed_in?(executable, env) do
    argv = ["agent", "--no-leader", "stdio"]
    opts = [executable: executable, argv: argv, env: env, timeout: 8000, cached_login: true]
    match?({:ok, _reply}, probe(opts))
  end

  defp probe(opts) do
    with {:ok, exe} <- executable(opts) do
      cwd = Keyword.get_lazy(opts, :cwd, fn -> Path.join(Ontic.Paths.state_dir(), "canary") end)
      _ = File.mkdir_p(cwd)
      timeout = Keyword.get(opts, :timeout, to_timeout(second: 30))

      options = [
        :stdin,
        :stdout,
        :stderr,
        :monitor,
        :kill_group,
        {:group, 0},
        {:kill_timeout, 1},
        {:cd, cwd},
        {:env, Ontic.Runtime.ChildEnv.scrub_exec_env(Keyword.get(opts, :env, []))}
      ]

      case :exec.run([exe | Keyword.get(opts, :argv, [])], options) do
        {:ok, pid, os_pid} ->
          try do
            :exec.send(os_pid, Jason.encode!(ACP.initialize_request(1)) <> "\n")
            deadline = System.monotonic_time(:millisecond) + timeout

            with {:ok, reply} <- await(os_pid, "", deadline, timeout, 1) do
              if opts[:cached_login],
                do: cached_login(os_pid, reply, deadline, timeout),
                else: {:ok, reply}
            end
          after
            stop(pid, os_pid)
          end

        {:error, reason} ->
          {:error, "the system did not start it (#{inspect(reason)})"}
      end
    end
  end

  defp executable(opts) do
    case Keyword.get(opts, :executable) do
      "/" <> _ = path -> {:ok, path}
      _ -> {:error, "no program is set up here"}
    end
  end

  defp cached_login(pid, reply, deadline, timeout) do
    with %{"authMethods" => methods, "_meta" => %{"defaultAuthMethodId" => "cached_token"}}
         when is_list(methods) <- reply,
         true <- Enum.any?(methods, &match?(%{"id" => "cached_token"}, &1)),
         request = %{
           jsonrpc: "2.0",
           id: 2,
           method: "authenticate",
           params: %{methodId: "cached_token"}
         },
         :ok <- :exec.send(pid, Jason.encode!(request) <> "\n"),
         {:ok, result} when map_size(result) == 0 <- await(pid, "", deadline, timeout, 2) do
      {:ok, reply}
    else
      _ -> {:error, :unverified}
    end
  end

  defp await(os_pid, buffer, deadline, timeout, id) do
    case reply_in(buffer, id) do
      {:ok, reply} ->
        {:ok, reply}

      {:refused, _} = refused ->
        refused

      :none ->
        left = max(deadline - System.monotonic_time(:millisecond), 0)

        receive do
          {:stdout, ^os_pid, chunk} ->
            await(os_pid, buffer <> chunk, deadline, timeout, id)

          {:stderr, ^os_pid, _chunk} ->
            await(os_pid, buffer, deadline, timeout, id)

          {:DOWN, ^os_pid, :process, _pid, _reason} = down ->
            send(self(), down)
            {:error, "it ended before it answered"}
        after
          left -> {:error, "no answer within #{div(timeout, 1000)} s"}
        end
    end
  end

  # The first complete line that answers the current request. Other lines are skipped.
  defp reply_in(buffer, id) do
    case String.split(buffer, "\n", parts: 2) do
      [line, rest] ->
        case Jason.decode(line) do
          {:ok, %{"id" => ^id, "result" => %{} = result}} ->
            {:ok, result}

          {:ok, %{"id" => ^id, "error" => error}} ->
            {:refused, "initialize failed: #{inspect(error)}"}

          _other ->
            reply_in(rest, id)
        end

      [_partial] ->
        :none
    end
  end

  # Closes stdin, waits a moment for the harness to exit, then stops it, so
  # no process outlives run/2.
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
end
