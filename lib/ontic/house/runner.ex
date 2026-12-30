defmodule Ontic.House.Runner do
  @moduledoc """
  Runs Ontic's own model once with no tools (ontic.house.req.lean_runner):
  one system prompt, one user prompt on stdin, one answer, and nothing
  kept. It follows `Ontic.Harness.Models.Refresh`: the same executable
  (`Ontic.Runtime.Launch.executable/1`), the profile's home
  (`Ontic.Runtime.Profiles.fetch/2`) with an agent shell's variables unset
  (`Ontic.Runtime.Profiles.process_env/2`), an empty `state/house` folder
  as its working folder, and erlexec with `kill_group`, stopped after 60
  seconds or the pick's own `timeout`.

  Claude runs `--print` with its tools, MCP servers, setting files, hooks
  and session file all off, and `--system-prompt` in place of Claude
  Code's own, which is where most of the input goes otherwise. It opens no
  file that the prompt names after an @. Codex runs
  `exec --ephemeral` read-only with no MCP servers and writes its last
  message to a file Ontic reads. `restricted` turns off
  its shell and all it could read, start or reach. A Codex that does not know
  one of those switches runs once more without the newer ones.
  `scripts/probes/sealed.py` checks both programs. Antigravity and Grok cannot turn their
  tools off, so Ontic does not run them here.

  This is Ontic's own process, not an agent's shell, so `Ontic.Runtime.Gate`
  does not apply to it.
  """
  require Logger

  alias Ontic.Runtime.{Launch, Profiles}

  @timeout to_timeout(second: 60)

  # Without its shell Codex keeps tools. One opens a picture that the prompt names, and others
  # start agents or reach what the account is connected to. These switches turn them off.
  @more_tools_off [
    "--no-subagents"
    | Enum.flat_map(
        ~w(view_image apps multi_agent multi_agent_v2 code_mode_host image_generation goals),
        &["--disable", &1]
      )
  ]

  @type pick :: %{
          required(:harness) => atom(),
          required(:model) => String.t(),
          required(:profile) => String.t(),
          optional(:restricted) => boolean(),
          optional(:timeout) => timeout()
        }
  @type answer :: %{
          required(:text) => String.t(),
          required(:usage) => map(),
          optional(:model) => String.t() | nil
        }

  @callback run(pick(), String.t(), String.t()) :: {:ok, answer()} | {:error, String.t()}

  @doc "The harnesses this runner can run with every tool off."
  @spec harnesses() :: [atom()]
  def harnesses, do: [:claude, :codex]

  @doc """
  The argv after the executable for `pick`, with `system` as the system
  prompt. `out` is the file Codex writes its last message to.
  """
  @spec argv(pick(), String.t(), Path.t() | nil) :: [String.t()]
  def argv(%{harness: :claude, model: model}, system, _out) do
    ~w(--print --output-format json --max-turns 1 --no-session-persistence) ++
      ["--model", model, "--tools", "", "--strict-mcp-config"] ++
      ["--mcp-config", ~s({"mcpServers":{}}), "--setting-sources", ""] ++
      ["--settings", ~s({"disableAllHooks":true}), "--system-prompt", system]
  end

  def argv(%{harness: :codex, restricted: true} = pick, system, out) do
    ["exec" | args] = argv(Map.delete(pick, :restricted), system, out)
    disabled = Enum.flat_map(~w(shell_tool unified_exec hooks plugins), &["--disable", &1])
    ["exec" | @more_tools_off ++ disabled ++ ["-c", ~s(web_search="disabled") | args]]
  end

  def argv(%{harness: :codex, model: model}, _system, out) do
    ~w(exec --ephemeral --skip-git-repo-check --color never -s read-only) ++
      ["-c", ~s(approval_policy="never"), "-c", "mcp_servers={}"] ++
      ["-c", "check_for_update_on_startup=false", "-m", model] ++
      ["--output-last-message", out, "-"]
  end

  @doc """
  Runs `pick` once on `prompt` under `system`: `{:ok, %{text:, usage:, model:}}`
  with the model's answer, or `{:error, text}` in words. `model` is the exact
  model that answered, nil when the program does not say (Codex).
  """
  @spec run(pick(), String.t(), String.t()) :: {:ok, answer()} | {:error, String.t()}
  def run(%{harness: harness, profile: profile} = pick, system, prompt)
      when harness in [:claude, :codex] do
    with {:ok, exe} <- Launch.executable(harness),
         {:ok, home} <- Profiles.fetch(harness, profile) do
      cwd = Path.join(Ontic.Paths.state_dir(), "house")
      File.mkdir_p!(cwd)
      out = Path.join(System.tmp_dir!(), "ontic-house-#{System.unique_integer([:positive])}.txt")

      # Codex reads the system prompt from the prompt itself.
      input = if harness == :codex, do: system <> "\n\n" <> prompt, else: prompt

      try do
        with {:ok, stdout} <-
               ask(
                 exe,
                 argv(pick, system, out),
                 &exec(&1, input, cwd, env(harness, home), Map.get(pick, :timeout, @timeout))
               ) do
          answer(harness, stdout, out)
        end
      after
        File.rm(out)
      end
    else
      {:error, reason} ->
        {:error, "#{label(harness)} on #{profile} could not start: #{words(reason)}"}
    end
  end

  def run(%{harness: harness}, _system, _prompt),
    do: {:error, "#{label(harness)} cannot run with its tools off, so Ontic does not use it."}

  # Codex refuses to start on a switch it does not know, and a later version can drop one. The
  # run goes on without the newer switches then, since a judge must not stop over them.
  defp ask(exe, ["exec" | args] = argv, start) do
    answer = start.([exe | argv])

    if List.starts_with?(args, @more_tools_off) and unknown_switch?(answer) do
      {:error, why} = answer
      [line | _rest] = String.split(why, "\n")
      Logger.warning("Codex runs once more without the switches for its other tools: #{line}")
      start.([exe, "exec" | Enum.drop(args, length(@more_tools_off))])
    else
      answer
    end
  end

  defp ask(exe, argv, start), do: start.([exe | argv])

  defp unknown_switch?({:error, why}),
    do: why =~ ~r/unknown feature|unexpected argument|try '--help'/i

  defp unknown_switch?({:ok, _stdout}), do: false

  # The shims read a profile's home against HOME, and Claude finds its login
  # in the keychain under HOME, so the run gets this host's home
  # (`config :ontic, Ontic.House.Runner, home: path` names another).
  # Claude opens a file, a folder or a picture that the prompt names after an @, also with its
  # tools off. The variable stops that.
  defp env(harness, home) do
    user_home = Ontic.Env.get(__MODULE__, [])[:home] || Ontic.Paths.home()
    own = if harness == :claude, do: [{"CLAUDE_CODE_DISABLE_ATTACHMENTS", "1"}], else: []
    [{"HOME", user_home} | own] ++ Profiles.process_env(harness, home)
  end

  @doc """
  Runs `argv` in `cwd` under `env` with `input` on stdin, as one process
  group erlexec stops after `timeout`: `{:ok, stdout}` when it exits 0,
  else `{:error, words}`. `Ontic.ImageGen.Runner` runs its CLIs through it.
  """
  @spec exec([String.t()], iodata(), Path.t(), list(), timeout()) ::
          {:ok, String.t()} | {:error, String.t()}
  def exec(argv, input, cwd, env, timeout \\ @timeout) do
    if Ontic.Application.quiet?(),
      do: {:error, "Ontic runs quiet, for reading only"},
      else: run_model(argv, input, cwd, env, timeout)
  end

  defp run_model(argv, input, cwd, env, timeout) do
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
        # A child that exits immediately can close stdin before :exec.send completes;
        # ignore send errors so collect/5 reports the real exit status and stderr.
        _ = safe_send(os_pid, input)
        _ = safe_send(os_pid, :eof)
        collect(pid, os_pid, "", "", {System.monotonic_time(:millisecond) + timeout, timeout})

      {:error, reason} ->
        {:error, "it did not start: #{words(reason)}"}
    end
  end

  @doc "Ends the run that `pid` waits for. One that waits for none ends its next run at once."
  @spec stop(pid()) :: :ok
  def stop(pid) do
    send(pid, {__MODULE__, :stop})
    :ok
  end

  defp safe_send(os_pid, data) do
    :exec.send(os_pid, data)
  catch
    :exit, _ -> {:error, :exited}
  end

  defp collect(pid, os_pid, out, err, {at, timeout} = deadline) do
    left = max(at - System.monotonic_time(:millisecond), 0)

    receive do
      {:stdout, ^os_pid, chunk} ->
        collect(pid, os_pid, out <> chunk, err, deadline)

      {:stderr, ^os_pid, chunk} ->
        collect(pid, os_pid, out, err <> chunk, deadline)

      {:DOWN, ^os_pid, :process, ^pid, :normal} ->
        {:ok, out}

      {:DOWN, ^os_pid, :process, ^pid, reason} ->
        {:error, "it stopped with #{exit_words(reason)}#{tail(err <> said(out))}"}

      {__MODULE__, :stop} ->
        end_run(pid, os_pid)
        {:error, "it was stopped"}
    after
      left ->
        end_run(pid, os_pid)
        {:error, "it gave no answer within #{div(timeout, 1000)} seconds"}
    end
  end

  defp end_run(pid, os_pid) do
    Ontic.Ops.Cmd.stop(os_pid)
    drain(pid, os_pid, System.monotonic_time(:millisecond) + 500)
  end

  defp drain(pid, os_pid, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:stdout, ^os_pid, _chunk} -> drain(pid, os_pid, deadline)
      {:stderr, ^os_pid, _chunk} -> drain(pid, os_pid, deadline)
      {:DOWN, ^os_pid, :process, ^pid, _reason} -> flush_remaining(os_pid)
    after
      left -> flush_remaining(os_pid)
    end
  end

  defp flush_remaining(os_pid) do
    receive do
      {:stdout, ^os_pid, _} -> flush_remaining(os_pid)
      {:stderr, ^os_pid, _} -> flush_remaining(os_pid)
      {:DOWN, ^os_pid, :process, _, _} -> flush_remaining(os_pid)
    after
      0 -> :ok
    end
  end

  defp answer(:claude, stdout, _out) do
    case Jason.decode(stdout) do
      {:ok, %{"is_error" => false, "result" => text} = result} when is_binary(text) ->
        {:ok, %{text: text, usage: Map.get(result, "usage", %{}), model: exact_model(result)}}

      {:ok, %{"result" => text}} when is_binary(text) ->
        {:error, "Claude answered with an error: #{String.slice(text, 0, 200)}"}

      _ ->
        {:error, "Claude's answer was not the JSON Ontic asked for"}
    end
  end

  defp answer(:codex, _stdout, out) do
    case File.read(out) do
      {:ok, text} when text != "" -> {:ok, %{text: text, usage: %{}, model: nil}}
      _ -> {:error, "Codex wrote no answer"}
    end
  end

  # Claude counts its tokens per exact model. The one that wrote most answered.
  defp exact_model(%{"modelUsage" => used}) when is_map(used) and used != %{} do
    {model, _usage} = Enum.max_by(used, fn {_model, usage} -> usage["outputTokens"] || 0 end)
    model
  end

  defp exact_model(_result), do: nil

  # Claude's JSON names its error in `result`.
  defp said(out) do
    case Jason.decode(out) do
      {:ok, %{"result" => text}} when is_binary(text) -> text
      _ -> out
    end
  end

  defp tail(""), do: ""
  defp tail(err), do: ": " <> (err |> String.trim() |> String.slice(-300, 300))

  defp exit_words({:exit_status, status}), do: "exit status #{status}"
  defp exit_words(reason), do: "no exit status. " <> words(reason)

  defp words(reason) when is_binary(reason), do: reason
  defp words(reason), do: Ontic.Reason.words(reason, "Ontic's model")

  defp label(harness), do: Ontic.Harness.label(harness)
end
