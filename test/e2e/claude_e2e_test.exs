defmodule Ontic.E2E.ClaudeE2ETest do
  # Claude end to end on homebox (make e2e): real sessions through
  # Runtime.start_session/2 on the installed claude, through the agent shim,
  # on the cheapest model (haiku) and the owner's personal profile, whose
  # account has claude.ai connectors. The agent endpoint serves /mcp on a
  # free loopback port beside a stub /gate that allows every call (stage
  # C3 builds the real one), and the definition's mcpd mount points at a
  # closed port, never the live mcpd. HOME is a tmp dir; the real home is
  # only where the shim and the profile live.
  use Ontic.DataCase, async: false

  import Ontic.ToolsHelpers, only: [seed!: 0, put_env: 2, use_secrets: 1]

  alias Ontic.{Agents, Ontology, Repo, Runtime}
  alias Ontic.Harness.History.Claude, as: History
  alias Ontic.Runtime.Recovery
  alias Ontic.Sessions.Session

  @moduletag e2e: true
  @moduletag timeout: 600_000

  defmodule GateStub do
    @moduledoc false
    # Stands in for stage C3's /gate, which warden's ontic-gate guard asks
    # about every Bash and MCP call in a session with ONTIC_SESSION set: it
    # allows everything. Every other path goes to the agent endpoint.
    @behaviour Plug

    @impl Plug
    def init(opts), do: opts

    @impl Plug
    def call(%Plug.Conn{path_info: ["gate" | _]} = conn, _opts) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"decision":"allow","reason":"e2e stub gate"}))
    end

    def call(conn, _opts), do: OnticWeb.AgentEndpoint.call(conn, [])
  end

  setup do
    use_secrets(impl: Ontic.ToolsHelpers)
    seeded = seed!()
    home = Ontic.TestTripwire.real_home()

    registry = Ontic.TestTmp.dir!("e2e-registry")
    config = Path.join([registry, "claude-profiles", "config.json"])
    File.mkdir_p!(Path.dirname(config))
    # The tier moves HOME to tmp; Claude finds its login in the keychain
    # under the real one, as it does under launchd.
    profiles = %{
      "personal" => %{
        "config_dir" => Path.join(home, ".claude-personal"),
        "env" => %{"HOME" => home}
      }
    }

    File.write!(config, Jason.encode!(%{"profiles" => profiles}))

    server =
      start_supervised!({Bandit, plug: GateStub, ip: {127, 0, 0, 1}, port: 0, startup_log: false})

    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)

    put_env(Ontic.Runtime.Profiles, root: registry)
    put_env(Ontic.Harness, modules: %{})
    put_env(Ontic.Mcpd, base_url: "http://127.0.0.1:9")

    put_env(Ontic.Runtime.Launch,
      shim_dir: Ontic.TestHost.shim_dir(),
      agent_url: "http://127.0.0.1:#{port}"
    )

    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(Ontic.Runtime.SessionSupervisor) do
        DynamicSupervisor.terminate_child(Ontic.Runtime.SessionSupervisor, pid)
      end
    end)

    {:ok, %{agent: agent!(seeded.triage), triage: seeded.triage}}
  end

  defp agent!(triage) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "e2e-#{System.unique_integer([:positive])}",
        name: "E2E agent",
        kind: :chat,
        project_id: triage.id,
        harness: :claude,
        model: "haiku",
        profile: "personal",
        permission: :ask,
        tools: ["ontology.*"],
        mcpd_mounts: ["mcpd"],
        instructions: "Answer in as few words as you can."
      })

    agent
  end

  defp start!(agent, opts \\ []) do
    {:ok, id} = Runtime.start_session(agent, opts)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    id
  end

  # The events of id until the turn ends, in order.
  defp events_until_turn_end(id, acc \\ []) do
    receive do
      {:session, ^id, {:event, %{event: {kind, _} = event}}}
      when kind in [:turn_done, :turn_failed] ->
        Enum.reverse([event | acc])

      {:session, ^id, {:event, %{event: event}}} ->
        events_until_turn_end(id, [event | acc])

      {:session, ^id, {:status, :ended}} ->
        flunk("session #{id} ended mid-turn: #{inspect(Repo.get!(Session, id).end_reason)}")
    after
      240_000 -> flunk("no turn end within 240 s; events: #{inspect(Enum.reverse(acc))}")
    end
  end

  @tag spec: "ontic.harness.claude.req.mcp_set_exact"
  @tag spec: "ontic.harness.claude.scn.e2e_mcp_set"
  @tag spec: "ontic.harness.claude.req.foreign_server_ends_session"
  @tag spec: "ontic.harness.claude.req.ontology_search_e2e"
  @tag spec: "ontic.harness.claude.scn.e2e_ontology_search"
  test "a haiku session lists exactly ontic and its mount, and ontology.search over /mcp completes",
       %{agent: agent, triage: triage} do
    {:ok, _} =
      Ontology.assert(:owner, %{
        subject_id: triage.node_id,
        predicate: "note",
        value: "Support triage polls Salesforce every 15 minutes",
        project_id: triage.id
      })

    id = start!(agent)

    :ok =
      Runtime.send_message(
        id,
        "e2e-1",
        "Call ontology.search for Support triage and reply with the first fact ref."
      )

    events = events_until_turn_end(id)

    {:session_started, started} = Enum.find(events, &match?({:session_started, _}, &1))
    assert Enum.sort(started.mcp.servers) == ["mcpd", "ontic"]
    refute Enum.any?(started.mcp.servers, &String.starts_with?(&1, "claude.ai"))
    assert started.mcp.foreign == []
    refute Enum.any?(events, &match?({:notice, _}, &1))

    {:tool_started, %{call_id: call}} =
      Enum.find(events, &match?({:tool_started, %{name: "mcp__ontic__ontology_search"}}, &1))

    assert {:tool_updated, %{call_id: ^call, status: :completed}} =
             Enum.find(events, &match?({:tool_updated, %{call_id: ^call}}, &1))

    refute Enum.any?(events, &match?({:tool_updated, %{call_id: ^call, status: :failed}}, &1))
    assert List.last(events) |> elem(0) == :turn_done
    assert Repo.get!(Session, id).foreign_servers == []
    assert Repo.get!(Session, id).binary_version =~ ~r/\A\d+\.\d+\.\d+\z/
  end

  @tag spec: "ontic.harness.claude.req.resume_after_kill"
  @tag spec: "ontic.harness.claude.scn.beam_kill_resume"
  test "a session killed mid-turn resumes by id through Recovery and finishes the turn", %{
    agent: agent
  } do
    id = start!(agent)

    :ok =
      Runtime.send_message(
        id,
        "e2e-2",
        "Run the Bash command: sleep 15 && echo SLEPT-E2E . Then reply with its output."
      )

    assert_receive {:session, ^id, {:event, %{event: {:tool_started, %{name: "Bash"}}}}}, 240_000
    row = Repo.get!(Session, id)
    hsid = row.harness_session_id
    assert is_binary(hsid)

    # The BEAM's death as the session sees it: the process goes with no
    # cleanup, its harness with it, and the record stays live mid-turn.
    pid = Runtime.whereis(id)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    assert Repo.get!(Session, id).status in [:running, :waiting]

    assert [{^id, :resumed}] =
             Recovery.run([Repo.reload!(row)], &Runtime.start_session(&1.agent_id, resume: &1))

    %{os_pid: os_pid} = Runtime.info(id)
    {args, 0} = System.cmd("ps", ["-o", "args=", "-p", to_string(os_pid)])
    assert args =~ "--resume #{hsid}"

    events = events_until_turn_end(id)
    assert List.last(events) |> elem(0) == :turn_done

    row = Repo.get!(Session, id)
    refute row.end_reason == :host_restarted
    refute Repo.exists?(from s in Session, where: s.handoff_from_id == ^id)
    {:session_started, started} = Enum.find(events, &match?({:session_started, _}, &1))
    assert row.pointer["id"] == started.harness_session_id

    {:ok, messages} = History.read(row.pointer)
    texts = Enum.map(messages, & &1.text)
    assert Enum.any?(texts, &(&1 =~ "sleep 15 && echo SLEPT-E2E"))
    assert Enum.any?(texts, &(&1 =~ Recovery.continue_line()))
  end
end
