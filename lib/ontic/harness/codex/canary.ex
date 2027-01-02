defmodule Ontic.Harness.Codex.Canary do
  @moduledoc """
  The model-free Codex protocol canary (ontic.harness.codex.protocol_canary;
  04b T6). It catches an upgraded codex before a turn breaks on it:

    1. it starts `codex app-server` through the agent shim, sends
       `initialize` and nothing else, so no thread starts and no model runs,
       and reads the version Codex reports;
    2. it runs `codex app-server generate-json-schema --experimental` into a tmp directory
       and holds the fresh bundle to the part of the protocol Ontic uses
       (`check_schema/1`, `Ontic.Harness.Codex.Schema.check_contract/1`).

  It reports `:match` when `initialize` answers and the fresh schema still
  has every method, sent key, read field and matched enum value Ontic
  relies on. New files, methods, optional fields, fields Codex starts to
  send and enum values pass, so an additive codex release is a match.
  When Codex answers otherwise it reports `:drift`, naming each method and
  field that broke. When Codex does not start, ends early or gives no answer
  in time it reports `:no_answer` with the reason, and after a silent
  `initialize` it does not start Codex again for the schema. It runs under a `CODEX_HOME` of
  its own that holds no login, so it needs no profile and runs none of
  the owner's hooks. No codex process outlives `run/1`. It never raises: a
  schema it cannot read is drift too.

  `Ontic.Canary.run(:codex, opts)` calls it, so `bin/ontic-ship`,
  `/healthz` and the nightly `Ontic.Jobs.ProtocolCanary` reach it through
  the entry points stage C2 built.

  Options, merged over `config :ontic, Ontic.Harness.Codex.Canary`:
  `:executable` (default Codex's agent shim, `Ontic.Runtime.Launch.executable/1`),
  `:home` (default `canary/codex-home` in Ontic's state directory), `:env`,
  `:timeout` (milliseconds for each step, default 30 seconds) and `:now`.
  """

  alias Ontic.Harness.Codex
  alias Ontic.Harness.Codex.Schema
  alias Ontic.Runtime.Launch

  @type result :: %{
          harness: :codex,
          status: :match | :drift | :no_answer,
          version: String.t() | nil,
          differences: [String.t()],
          at: DateTime.t()
        }

  @doc "Runs the canary once and returns its result."
  @spec run(keyword()) :: result()
  def run(opts \\ []) do
    opts = Keyword.merge(Ontic.Env.get(__MODULE__, []), opts)
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    case setup(opts) do
      {:ok, exe, env, cwd} ->
        timeout = Keyword.get(opts, :timeout, to_timeout(second: 30))
        {version, init} = initialize(exe, env, cwd, timeout)

        with {:ok, init} <- init,
             {:ok, schema} <- fresh_schema(exe, env, cwd, timeout) do
          differences = init ++ schema
          status = if differences == [], do: :match, else: :drift
          result(status, version, differences, now)
        else
          {:error, why} -> result(:no_answer, version, [why], now)
        end

      {:error, why} ->
        result(:no_answer, nil, [why], now)
    end
  end

  defp result(status, version, differences, now),
    do: %{harness: :codex, status: status, version: version, differences: differences, at: now}

  defp setup(opts) do
    exe =
      case Keyword.fetch(opts, :executable) do
        {:ok, path} -> {:ok, path}
        :error -> Launch.executable(:codex)
      end

    case exe do
      {:ok, exe} ->
        home =
          Keyword.get_lazy(opts, :home, fn ->
            Path.join(Ontic.Paths.state_dir(), "canary/codex-home")
          end)

        cwd = Path.join(Ontic.Paths.state_dir(), "canary")
        _ = File.mkdir_p(home)
        _ = File.mkdir_p(cwd)

        env =
          if Ontic.Runtime.Profiles.native?(),
            do: Ontic.Runtime.ChildEnv.native(home),
            else:
              Ontic.Runtime.ChildEnv.scrub_exec_env([
                {"CODEX_HOME", home} | Keyword.get(opts, :env, [])
              ])

        {:ok, exe, env, cwd}

      {:error, _reason} ->
        {:error, "no Codex program is set up here"}
    end
  end

  ## initialize

  defp initialize(exe, env, cwd, timeout) do
    argv = [exe, "app-server", "-c", "check_for_update_on_startup=false"]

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
          request = %{"id" => 1, "method" => "initialize", "params" => Codex.initialize_params()}
          :exec.send(os_pid, Jason.encode!(request) <> "\n")

          case await(os_pid, "", System.monotonic_time(:millisecond) + timeout, timeout) do
            {:ok, %{"result" => %{"userAgent" => agent}}} ->
              {version(agent), {:ok, []}}

            {:ok, %{"error" => error}} ->
              {nil, {:ok, ["initialize answered an error: #{inspect(error["message"])}"]}}

            {:ok, _other} ->
              {nil, {:ok, ["initialize answered without a userAgent"]}}

            {:error, _why} = error ->
              {nil, error}
          end
        after
          stop(pid, os_pid)
        end

      {:error, reason} ->
        {nil, {:error, "the system did not start it (#{inspect(reason)})"}}
    end
  end

  defp await(os_pid, buffer, deadline, timeout) do
    case reply_in(buffer) do
      {:ok, reply} ->
        {:ok, reply}

      :none ->
        left = max(deadline - System.monotonic_time(:millisecond), 0)

        receive do
          {:stdout, ^os_pid, chunk} ->
            await(os_pid, buffer <> chunk, deadline, timeout)

          {:stderr, ^os_pid, _chunk} ->
            await(os_pid, buffer, deadline, timeout)

          {:DOWN, ^os_pid, :process, _pid, _reason} = down ->
            send(self(), down)
            {:error, "it ended before it answered"}
        after
          left -> {:error, "no answer within #{div(timeout, 1000)} s"}
        end
    end
  end

  defp reply_in(buffer) do
    case String.split(buffer, "\n", parts: 2) do
      [line, rest] ->
        case Jason.decode(line) do
          {:ok, %{"id" => 1} = reply} -> {:ok, reply}
          _ -> reply_in(rest)
        end

      [_partial] ->
        :none
    end
  end

  defp version(agent) when is_binary(agent) do
    case Regex.run(~r{\A[^/\s]+/(\d+\.\d+\.\d+[^\s]*)}, agent) do
      [_, version] -> version
      _ -> nil
    end
  end

  defp version(_agent), do: nil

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

  ## The fresh schema

  @max_differences 10

  defp fresh_schema(exe, env, cwd, timeout) do
    out = Path.join(System.tmp_dir!(), "ontic-codex-schema-#{System.unique_integer([:positive])}")
    argv = [exe, "app-server", "generate-json-schema", "--experimental", "--out", out]

    options = [
      :monitor,
      :kill_group,
      {:group, 0},
      {:stdout, :null},
      {:stderr, :null},
      {:cd, cwd},
      {:env, env},
      {:kill_timeout, 1}
    ]

    try do
      with {:ok, pid, os_pid} <- :exec.run(argv, options),
           :normal <- await_end(pid, os_pid, timeout) do
        {:ok, check_schema(out)}
      else
        _unfinished -> {:error, "it did not finish writing its schema"}
      end
    after
      File.rm_rf(out)
    end
  end

  defp await_end(pid, os_pid, timeout) do
    receive do
      {:DOWN, ^os_pid, :process, ^pid, reason} -> reason
    after
      timeout ->
        Ontic.Ops.Cmd.stop(os_pid)

        receive do
          {:DOWN, ^os_pid, :process, ^pid, _reason} -> :timeout
        after
          5_000 -> :timeout
        end
    end
  end

  @doc """
  What breaks Ontic's contract in the schema generated into `dir`, empty
  when nothing does. A missing or unreadable bundle is one difference. The
  same difference is listed once, and past #{@max_differences} the rest are
  counted as "and N more", so one removed shared definition stays readable
  on Pending and `/healthz`.
  """
  @spec check_schema(Path.t()) :: [String.t()]
  def check_schema(dir) do
    case dir |> Schema.check_contract_dir() |> Enum.uniq() |> Enum.split(@max_differences) do
      {shown, []} -> shown
      {shown, rest} -> shown ++ ["and #{length(rest)} more"]
    end
  end
end
