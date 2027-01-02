defmodule Ontic.Host.CodexHostTest do
  # Stage G1 against the installed codex-cli (0.174.0 or a later additive
  # release) through the codex agent shim, with no model call: the protocol
  # canary (initialize and the contract check on a fresh schema), the
  # nightly job on a fresh schema that lost a param Ontic sends, and a
  # session that starts a thread under a tmp CODEX_HOME and records the
  # version the binary reports. HOME and the XDG roots are a tmp
  # dir (make gates-host); the real home is only where the agent shim lives,
  # and nothing here writes there.
  use Ontic.DataCase, async: false

  import Ontic.ToolsHelpers, only: [seed!: 0, put_env: 2, use_secrets: 1]

  alias Ontic.{Agents, Canary, Pending, Repo, Runtime}
  alias Ontic.Harness.Codex.Canary, as: CodexCanary
  alias Ontic.Jobs.ProtocolCanary
  alias Ontic.Sessions.Session

  @moduletag :host
  @moduletag timeout: 300_000

  defmodule BrokenSchema do
    @moduledoc false
    # The nightly job's canary, narrowed to Codex: the real probe on the
    # installed binary, with its schema check swapped for a broken copy.
    def harnesses, do: [:codex]

    def run(:codex, opts) do
      result = Canary.run(:codex, opts)
      broken = CodexCanary.check_schema(Ontic.Env.get(__MODULE__, [])[:dir])
      differences = result.differences ++ broken

      %{
        result
        | status: if(differences == [], do: :match, else: :drift),
          differences: differences
      }
    end
  end

  defp shims,
    do: Ontic.TestHost.shim_dir()

  defp shim, do: Path.join(shims(), "codex")

  defp alive?(pid),
    do: match?({_, 0}, System.cmd("kill", ["-0", to_string(pid)], stderr_to_stdout: true))

  defp semver?(version), do: is_binary(version) and version =~ ~r/^\d+\.\d+\.\d+/

  defp codex_pids do
    {out, _} = System.cmd("pgrep", ["-f", "codex app-server"], stderr_to_stdout: true)
    out |> String.split() |> MapSet.new()
  end

  @tag spec: "ontic.harness.codex.protocol_canary"
  @tag spec: "ontic.harness.codex.scenario.canary_matches"
  @tag spec: "ontic.harness.codex.scenario.canary_drift"
  test "installed codex matches the canary without rollouts, and a drifted schema opens one nightly drift item" do
    home = Ontic.TestTmp.dir!("codex-canary-home")
    before = codex_pids()

    assert %{status: :match, version: version, differences: []} =
             CodexCanary.run(executable: shim(), home: home)

    assert semver?(version)
    assert Path.wildcard(Path.join(home, "sessions/**/rollout-*.jsonl")) == []
    assert MapSet.subset?(codex_pids(), before)
    assert Pending.open_for(:protocol_drift, "harness", "codex") == []

    fresh = Ontic.TestTmp.dir!("fresh-codex-schema")

    {_, 0} =
      System.cmd(shim(), ["app-server", "generate-json-schema", "--experimental", "--out", fresh],
        env: [{"CODEX_HOME", Ontic.TestTmp.dir!("codex-schema-home")}],
        stderr_to_stdout: true
      )

    assert CodexCanary.check_schema(fresh) == []

    bundle = Path.join(fresh, "codex_app_server_protocol.schemas.json")

    broken =
      bundle
      |> File.read!()
      |> Jason.decode!()
      |> update_in(
        ["definitions", "v2", "ThreadStartParams", "properties"],
        &Map.delete(&1, "developerInstructions")
      )

    File.write!(bundle, Jason.encode!(broken))
    difference = "thread/start: params.developerInstructions is not in the schema"
    assert CodexCanary.check_schema(fresh) == [difference]

    put_env(CodexCanary, executable: shim(), home: Ontic.TestTmp.dir!("codex-canary-home"))
    put_env(ProtocolCanary, canary: BrokenSchema)
    put_env(BrokenSchema, dir: fresh)
    on_exit(fn -> :persistent_term.erase({Canary, :codex}) end)

    assert :ok = ProtocolCanary.perform(%Oban.Job{args: %{}})
    assert :ok = ProtocolCanary.perform(%Oban.Job{args: %{}})

    assert [item] = Pending.open_for(:protocol_drift, "harness", "codex")
    assert item.refs["differences"] == [difference]
    assert item.summary =~ "Codex" and item.summary =~ "developerInstructions"
    assert Canary.health_field() =~ "Codex: #{difference}"
  end

  @tag spec: "ontic.harness.codex.launch_profile"
  @tag spec: "ontic.harness.codex.thread_start_resume"
  test "a session on the real shim starts a thread under the profile's CODEX_HOME and records the reported version" do
    use_secrets(impl: Ontic.ToolsHelpers)
    seed!()

    server =
      start_supervised!(
        {Bandit, plug: OnticWeb.AgentEndpoint, ip: {127, 0, 0, 1}, port: 0, startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    home = Ontic.TestTmp.dir!("codex-team")
    registry = Ontic.TestTmp.dir!("codex-registry")
    config = Path.join([registry, "codex-profiles", "config.json"])
    File.mkdir_p!(Path.dirname(config))
    File.write!(config, Jason.encode!(%{"profiles" => %{"team" => %{"config_dir" => home}}}))

    put_env(Ontic.Runtime.Profiles, root: registry)
    put_env(Ontic.Harness, modules: %{})
    put_env(Ontic.Runtime.Launch, shim_dir: shims(), agent_url: "http://127.0.0.1:#{port}")

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ontic.Runtime.SessionSupervisor),
          do: DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
    end)

    {:ok, env} =
      Ontic.Projects.create(:owner, %{
        name: "Agent environment",
        slug: "agent-env",
        domain: :personal
      })

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "env-pm-codex",
        name: "Env PM",
        kind: :chat,
        project_id: env.id,
        harness: :codex,
        model: "gpt-5.6-luna",
        profile: "team",
        permission: :ask,
        instructions: "Answer briefly."
      })

    {:ok, id} = Runtime.start_session(agent)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))

    assert_receive {:session, ^id, {:event, %{event: {:session_started, started}}}}, 60_000
    assert semver?(started.version)
    assert "ontic" in started.mcp.servers

    session = Repo.get!(Session, id)
    assert session.binary_version == started.version
    assert %{"harness" => "codex", "home" => ^home, "id" => thread} = session.pointer
    assert is_binary(thread)

    %{os_pid: os_pid} = Runtime.info(id)
    :ok = Runtime.end_session(id)
    assert_receive {:session, ^id, {:status, :ended}}, 10_000
    refute alive?(os_pid)
  end
end
