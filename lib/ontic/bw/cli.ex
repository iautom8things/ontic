defmodule Ontic.Bw.CLI do
  @moduledoc """
  `Ontic.Bw` through the bw and bw-url executables. Arguments go in argv,
  never through a shell. bw runs with the `-C` board `Ontic.Bw` passes;
  bw-url runs in the board's directory, since it reads that repo's refs.

  Options from `config :ontic, Ontic.Bw.CLI`:

    * `:env` - `[{name, value}]` added to both commands' environment. Its
      `PATH` also decides which bw and bw-url run, so tests put
      test/support/bin first, and the host tier moves HOME and
      XDG_DATA_HOME into tmp.
    * `:timeout` - milliseconds a command may take (default 30000). A
      command still running then is killed with every process it started,
      since each command runs in a process group of its own, and answers
      that it did not finish.

  bw runs with `BW_CONFIG=/dev/null` unless `:env` sets one, so it reads
  no registry: every command names its board with `-C`. The owner's registry,
  the .bw file in their home, lists boards in their Documents folder, and under
  launchd bw blocked in open() on them until the timeout killed it, so the
  release's every bw command failed.
  """
  @behaviour Ontic.Bw

  alias Ontic.Ops.Cmd

  @default_timeout to_timeout(second: 30)

  @impl Ontic.Bw
  def run(args), do: run(args, [])

  @doc false
  def deadline, do: Process.get({__MODULE__, :deadline})

  @doc false
  def before_deadline(nil, fun), do: fun.()

  def before_deadline(deadline, fun) do
    key = {__MODULE__, :deadline}
    previous = Process.put(key, deadline)

    try do
      fun.()
    after
      if previous, do: Process.put(key, previous), else: Process.delete(key)
    end
  end

  def run(args, opts) do
    case exec("bw", args, opts) do
      {:ok, {{stdout, _stderr}, 0}} ->
        {:ok, stdout}

      {:ok, {{_stdout, stderr}, status}} ->
        {:error,
         "bw #{command(args)} failed (exit #{exit_label(status)}): #{stderr_excerpt(stderr)}"}

      {:error, why} ->
        {:error, why}
    end
  end

  def check_bundle do
    if Ontic.Instances.starter?() do
      case run(["--help"], provision: true, timeout: to_timeout(second: 3)) do
        {:ok, output} ->
          if output =~ "bw <command>" and output =~ "issue tracking",
            do: :ok,
            else: {:error, :missing_bundle}

        _ ->
          {:error, :missing_bundle}
      end
    else
      :ok
    end
  end

  @impl Ontic.Bw
  def url(board, id) do
    case exec("bw-url", [id], cd: board, retry_sighup?: true) do
      {:ok, {{stdout, _stderr}, 0}} ->
        link = String.trim(stdout)

        with false <- String.contains?(link, [" ", "\n", "\r", "\t"]),
             {:ok, %URI{scheme: scheme, host: host, userinfo: nil}}
             when scheme in ["https", "http"] and is_binary(host) and host != "" <- URI.new(link) do
          {:ok, link}
        else
          _ -> :bare
        end

      _exit_3_or_failure ->
        :bare
    end
  end

  defp exec(name, args, opts) do
    config = Ontic.Env.get(__MODULE__, [])
    env = config |> Keyword.get(:env, []) |> no_registry()

    timeout =
      Keyword.get_lazy(opts, :timeout, fn ->
        case deadline() do
          nil -> Keyword.get(config, :timeout, @default_timeout)
          expires -> max(expires - System.monotonic_time(:millisecond), 0)
        end
      end)

    executable =
      if opts[:provision],
        do: Ontic.Bw.Distribution.provisioner(env),
        else: Ontic.Bw.Distribution.executable(name, env)

    case executable do
      _ when timeout == 0 ->
        {:error, "#{name} did not finish within #{timeout} ms."}

      :missing_bundle ->
        {:error,
         "The bundled Beadwork executable is missing or cannot run. Build it with Ontic.Bw.Distribution.build!(Application.app_dir(:ontic, \"priv/beadwork\")) or reinstall Ontic."}

      nil ->
        {:error, "#{name} is not on PATH."}

      exe ->
        options =
          [
            timeout: timeout,
            separate_stderr?: true,
            env: Ontic.Bw.GitEnv.for_exec(env),
            retry_sighup?: opts[:retry_sighup?] || read_command?(args)
          ] ++
            if(opts[:cd], do: [cd: String.to_charlist(opts[:cd])], else: [])

        case Cmd.run_group(exe, args, options) do
          {:error, :timeout} -> {:error, "#{name} did not finish within #{timeout} ms."}
          {:error, why} -> {:error, "#{name} could not run#{reason(why)}."}
          result -> result
        end
    end
  end

  defp read_command?(["-C", _board, command | _]), do: command in ~w(list show export)
  defp read_command?(_args), do: false

  # The reason's tag only: an option erlexec refused can carry env values.
  defp reason(reason) when is_atom(reason), do: ": #{reason}"

  defp reason(reason) when is_tuple(reason) and is_atom(elem(reason, 0)),
    do: ": #{elem(reason, 0)}"

  defp reason(_reason), do: ""

  defp exit_label({:signal, signal}), do: "signal #{signal}"
  defp exit_label(code), do: code

  defp no_registry(env) do
    if List.keymember?(env, "BW_CONFIG", 0), do: env, else: [{"BW_CONFIG", "/dev/null"} | env]
  end

  defp command(["-C", _board, command | _]), do: command
  defp command(_args), do: ""

  defp stderr_excerpt(text) do
    case text |> String.replace_invalid() |> String.trim() do
      "" ->
        "no message"

      text when byte_size(text) <= 512 ->
        text

      text ->
        case :unicode.characters_to_binary(binary_part(text, 0, 512)) do
          {:incomplete, prefix, _rest} -> prefix
          prefix -> prefix
        end
    end
  end
end
