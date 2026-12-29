defmodule Ontic.Secrets.CLI do
  @moduledoc """
  `Ontic.Secrets` through the `secret-scan` CLI: the text goes to
  `secret-scan scan --json` on stdin, never in argv or the environment.

  secret-scan prints one JSON object per finding, one per line, with the
  finding's line, column and length, and exits 1 when it found any. A clean
  verdict is no output and exit 0. Anything else fails closed:

    * a line that is not a finding object: "printed output that is not JSON";
    * an exit status other than 0 or 1, or one that disagrees with the
      findings: "exited with status N";
    * an exit before it read all the text, or a `secret-scan` that cannot
      start;
    * no `secret-scan` on PATH.

  A scan that times out or is killed by a signal returns
  `{:error, {:unfinished, reason}}`. SIGHUP is the one exception: the
  scan runs once more because erlexec 2.6.3 can report a clean exit as
  SIGHUP when several children end together.

  A reason never quotes what secret-scan printed, since that output may echo
  the text.

  Options, merged over `config :ontic, Ontic.Secrets.CLI`:

    * `:timeout` - milliseconds to wait for a verdict (default 5000);
    * `:env` - `[{name, value}]` added to secret-scan's environment. Its
      `PATH` also decides which `secret-scan` runs.
  """
  @behaviour Ontic.Secrets

  require Logger

  alias Ontic.Ops.Cmd

  @default_timeout to_timeout(second: 5)
  @sighup {:error, {:unfinished, "secret-scan was killed by signal sighup"}}

  @impl Ontic.Secrets
  def screen(text, opts \\ [])

  def screen(text, opts) when is_binary(text) do
    if String.valid?(text),
      do: screen_valid(text, opts),
      else: {:error, "the text is not valid UTF-8"}
  end

  defp screen_valid(text, opts) do
    opts = Keyword.merge(Ontic.Env.get(__MODULE__, []), opts)
    env = Keyword.get(opts, :env, [])
    path = env |> List.keyfind("PATH", 0, {"PATH", System.get_env("PATH", "")}) |> elem(1)

    case :os.find_executable(~c"secret-scan", String.to_charlist(path)) do
      false -> {:error, "secret-scan is not on PATH"}
      exe -> scan(List.to_string(exe), text, env, Keyword.get(opts, :timeout, @default_timeout))
    end
  end

  defp scan(exe, text, env, timeout) do
    case run(exe, text, env, timeout) do
      @sighup ->
        Logger.warning(
          "Ontic.Secrets.CLI: secret-scan was killed by signal sighup; scanning once more"
        )

        run(exe, text, env, timeout)

      result ->
        result
    end
  end

  defp run(exe, text, env, timeout) do
    # Python reads stdin with universal newlines, which would turn a CR into a
    # line break and shift every column after it. A space keeps the offsets.
    input = String.replace(text, "\r", " ")

    options = [
      input: input,
      separate_stderr?: true,
      timeout: timeout,
      env: Enum.map([{"PYTHONIOENCODING", "utf-8"} | env], &charlists/1)
    ]

    case Cmd.run_group(exe, ["scan", "--json"], options) do
      {:ok, {{output, _stderr}, status}} ->
        verdict(status, output, text)

      {:error, :timeout} ->
        why = "secret-scan did not answer within #{timeout} ms"
        Logger.warning("Ontic.Secrets.CLI: #{why}")
        {:error, {:unfinished, why}}

      {:error, :stdin_closed} ->
        {:error, "secret-scan exited before it read all the text"}

      {:error, :runner_stopped} ->
        {:error, "secret-scan could not run"}

      {:error, why} ->
        {:error, "secret-scan could not start. " <> Ontic.Reason.words(why, "secret-scan")}
    end
  end

  defp charlists({name, value}), do: {String.to_charlist(name), String.to_charlist(value)}

  defp verdict(status, output, text) when status in [0, 1] do
    lines = output |> String.split("\n") |> Enum.reject(&(String.trim(&1) == ""))

    case parse(lines) do
      :error ->
        {:error, "secret-scan printed output that is not JSON (exit status #{status})"}

      {:ok, []} when status == 0 ->
        :clean

      {:ok, [_ | _] = found} when status == 1 ->
        spans(found, text)

      {:ok, found} ->
        {:error, "secret-scan exited with status #{status} after #{length(found)} finding(s)"}
    end
  end

  defp verdict({:signal, signal}, _output, _text),
    do: {:error, {:unfinished, "secret-scan was killed by signal #{signal}"}}

  defp verdict(status, _output, _text), do: {:error, "secret-scan exited with status #{status}"}

  defp parse(lines) do
    Enum.reduce_while(lines, {:ok, []}, fn line, {:ok, acc} ->
      case Jason.decode(line) do
        {:ok, %{"kind" => kind, "line" => l, "col" => c, "length" => n}}
        when is_binary(kind) and is_integer(l) and l > 0 and is_integer(c) and c > 0 and
               is_integer(n) and n > 0 ->
          {:cont, {:ok, [%{kind: kind, line: l, col: c, length: n} | acc]}}

        _other ->
          {:halt, :error}
      end
    end)
    |> case do
      {:ok, found} -> {:ok, Enum.reverse(found)}
      :error -> :error
    end
  end

  # secret-scan counts lines by "\n" and columns in codepoints from 1.
  defp spans(found, text) do
    chars = String.to_charlist(text)
    total = length(chars)

    starts =
      chars
      |> Enum.with_index()
      |> Enum.flat_map(fn {char, i} -> if char == ?\n, do: [i + 1], else: [] end)
      |> then(&List.to_tuple([0 | &1]))

    spans =
      for %{kind: kind, line: line, col: col, length: length} <- found,
          line <= tuple_size(starts),
          start = elem(starts, line - 1) + col - 1,
          start + length <= total,
          do: %{kind: kind, start: start, length: length}

    if length(spans) == length(found),
      do: {:found, spans},
      else: {:error, "secret-scan reported a finding outside the text"}
  end
end
