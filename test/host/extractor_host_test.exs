defmodule Ontic.Host.ExtractorHostTest do
  # Stage BS on homebox, model-free: the Backfill extractor definition's
  # launch on the installed claude, through the agent shim, against Ontic's
  # /mcp on a free loopback port, under a profile home that holds no login.
  # Claude names every tool it offers in its system/init line before it
  # would call a model, and then stops on the missing login. HOME is a tmp
  # dir (make gates-host); the real home is only where the shim lives.
  use Ontic.DataCase, async: false

  import Ontic.ToolsHelpers, only: [seed!: 0, put_env: 2, session!: 2, use_secrets: 1]

  alias Ontic.Agents
  alias Ontic.Harness.Claude
  alias Ontic.Runtime.Launch

  @moduletag :host
  @moduletag timeout: 120_000

  @builtin ~w(Bash Read Write Edit NotebookEdit Glob Grep WebFetch WebSearch Task Skill Monitor)

  setup do
    use_secrets(impl: Ontic.ToolsHelpers)
    seeded = seed!()

    registry = Ontic.TestTmp.dir!("extractor-registry")
    config = Path.join([registry, "claude-profiles", "config.json"])
    File.mkdir_p!(Path.dirname(config))
    profile_home = Ontic.TestTmp.dir!("extractor-claude-home")

    File.write!(
      config,
      Jason.encode!(%{"profiles" => %{"work" => %{"config_dir" => profile_home}}})
    )

    server =
      start_supervised!(
        {Bandit, plug: OnticWeb.AgentEndpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    shims = Ontic.TestHost.shim_dir()

    put_env(Ontic.Runtime.Profiles, root: registry)
    put_env(Launch, shim_dir: shims, agent_url: "http://127.0.0.1:#{port}")
    seeded
  end

  @tag spec: "ontic.runtime.session.req.launch_builtin_tools_off"
  @tag spec: "ontic.runtime.session.scenario.extractor_without_builtin_tools"
  @tag spec: "ontic.backfill.extractors_write_candidates"
  test "the extractor's Claude offers Ontic's archive and candidate tools and no shell or file tool",
       %{extractor: extractor, triage: triage} do
    version = Agents.current_version(extractor)
    assert version.builtin_tools == false

    session = session!(extractor, %{kind: :extractor, project_id: triage.id})
    {:ok, token} = Ontic.Tools.Tokens.issue(session.id)
    launching = %{id: session.id, kind: :extractor, token: token, mcpd: %{}}
    {:ok, launch} = Launch.build(version, launching, triage)

    File.mkdir_p!(Path.dirname(launch.mcp_config.path))
    File.write!(launch.mcp_config.path, launch.mcp_config.contents)
    File.chmod!(launch.mcp_config.path, 0o600)
    on_exit(fn -> File.rm(launch.mcp_config.path) end)
    File.mkdir_p!(launch.cwd)

    init = init_line(launch)

    assert init["mcp_servers"] |> Enum.map(& &1["name"]) == ["ontic"]
    tools = init["tools"]
    assert Enum.filter(tools, &(&1 in @builtin)) == []
    assert Enum.reject(tools, &String.starts_with?(&1, "mcp__ontic__")) == []
    assert "mcp__ontic__archive_read_chunk" in tools
    assert "mcp__ontic__candidates_propose" in tools
  end

  # Starts the launch as Ontic.Runtime.Session does, sends initialize and one
  # prompt, and returns the decoded system/init line. The process is gone
  # when it returns.
  defp init_line(launch) do
    argv = [launch.executable | Claude.argv(launch)]

    opts = [
      :stdin,
      :stdout,
      :stderr,
      :monitor,
      :kill_group,
      {:group, 0},
      {:kill_timeout, 1},
      {:cd, launch.cwd},
      {:env, launch.env}
    ]

    {:ok, pid, os_pid} = :exec.run(argv, opts)

    try do
      {[initialize], _state} = Claude.handshake(launch)
      :exec.send(os_pid, IO.iodata_to_binary(initialize))

      prompt = %{
        "type" => "user",
        "message" => %{"role" => "user", "content" => "List your tools."}
      }

      :exec.send(os_pid, Jason.encode!(prompt) <> "\n")

      await_init(os_pid, "", System.monotonic_time(:millisecond) + 60_000)
    after
      _ = :exec.stop(os_pid)

      receive do
        {:DOWN, ^os_pid, :process, ^pid, _reason} -> :ok
      after
        5_000 -> :ok
      end
    end
  end

  defp await_init(os_pid, buffer, deadline) do
    case String.split(buffer, "\n", parts: 2) do
      [line, rest] ->
        case Jason.decode(line) do
          {:ok, %{"type" => "system", "subtype" => "init"} = init} -> init
          _other -> await_init(os_pid, rest, deadline)
        end

      [_partial] ->
        receive do
          {:stdout, ^os_pid, chunk} ->
            await_init(os_pid, buffer <> chunk, deadline)

          {:stderr, ^os_pid, _chunk} ->
            await_init(os_pid, buffer, deadline)

          {:DOWN, ^os_pid, :process, _pid, reason} ->
            flunk("claude exited first: #{inspect(reason)}")
        after
          max(deadline - System.monotonic_time(:millisecond), 0) -> flunk("no system/init line")
        end
    end
  end
end
