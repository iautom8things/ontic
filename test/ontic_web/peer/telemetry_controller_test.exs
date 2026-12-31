defmodule OnticWeb.Peer.TelemetryControllerTest do
  # What a linked machine learns of who works here: only of the domains the link serves.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.host_telemetry"

  alias Ontic.{Domains, FleetStub, Instances, Projects, ToolsHelpers}
  alias Ontic.Ops.HostTelemetry
  alias Ontic.Ops.HostTelemetry.Working
  alias OnticWeb.LinkedTelemetry

  setup do
    ToolsHelpers.clean_secrets(%{})
    seeded = ToolsHelpers.seed!()
    FleetStub.use_stub!()
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", "#{scope}", scope)
    Domains.set_profile_domain(:owner, {:claude, "work"}, :work)
    seeded
  end

  defp link!(domains) do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: domains}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp call(status \\ 200, key \\ "operator") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, :get, "/peer/v1/operator/telemetry")
    |> json_response(status)
  end

  # A machine on which `sessions` work, each with a gigabyte.
  defp at_work!(sessions) do
    working = Working.name(for s <- sessions, do: {s.id, 0.1, 2 ** 30})
    name = :"telemetry_#{System.unique_integer([:positive])}"
    Ontic.TestEnv.put(HostTelemetry, name: name)

    read = %{
      kinds: fn -> %{cores: 4} end,
      cpu: fn -> nil end,
      memory: fn -> %{memory_total: 8 * 2 ** 30, memory_free: 2 ** 30} end,
      disk: fn -> %{} end,
      trees: fn -> %{} end,
      name: fn _used, _doing? -> working end
    }

    start_supervised!({HostTelemetry, name: name, poll: false, read: read, topic: "#{name}"})
    HostTelemetry.look("annex")
    HostTelemetry.tick()
    working
  end

  test "a link for one domain never hears of the other one's agents, nor that there are any",
       %{pm: pm, triage: triage} do
    {:ok, shed} = Projects.create(:owner, %{slug: "shed", name: "Shed", domain: :personal})
    session = &ToolsHelpers.session!(pm, Map.merge(%{turn: 0, harness: :claude}, &1))
    plan = session.(%{project_id: triage.id, domain: :work, kind: :helper, title: "Plan check"})
    # A personal project's helper that runs on the work login.
    seeds = session.(%{project_id: shed.id, domain: :work, kind: :helper, title: "Seed list"})
    idle = session.(%{project_id: triage.id, domain: :work, status: :idle})

    assert ["Plan check", "Seed list"] =
             [plan, seeds, idle] |> at_work!() |> Enum.map(& &1.name) |> Enum.sort()

    link!(["work"])
    answer = call()
    assert [%{"name" => "Plan check", "slug" => slug, "rss" => 1_073_741_824}] = answer["working"]
    assert slug == plan.id
    assert answer["working_count"] == 1
    assert %{"memory_total" => 8_589_934_592, "cores" => 4} = answer["telemetry"]
    refute inspect(answer) =~ "Seed"

    link!(["personal"])
    assert [%{"name" => "Seed list"}] = call()["working"]

    link!(["work", "personal"])
    assert %{"working_count" => 2} = call()
  end

  test "an agent of no domain crosses only over a link that serves both" do
    nobodys = [%{name: "Chief", domain: nil}]
    assert LinkedTelemetry.shared(nobodys, [:work]) == []
    assert LinkedTelemetry.shared(nobodys, []) == []
    assert LinkedTelemetry.shared(nobodys, [:work, :personal]) == nobodys
  end

  test "an agent's key gets nothing" do
    link!(["work"])
    assert call(403, "agent_work")
  end

  test "what a linked machine answers is read with care, and one out of reach says nothing" do
    agent = %{"name" => "Plan check", "harness" => "claude", "slug" => "plan", "cpu" => 0.2}

    answer = %{
      "telemetry" => %{"cpu" => 0.5, "cores" => 8, "memory_total" => "odd"},
      "working" => [
        Map.merge(agent, %{"domain" => "work", "rss" => 5}),
        Map.merge(agent, %{"domain" => "personal"}),
        %{"name" => "No harness"},
        "odd"
      ],
      "working_count" => 4
    }

    assert LinkedTelemetry.read("annex") == nil

    FleetStub.online!("annex", %{}, fn conn ->
      assert conn.request_path == "/peer/v1/operator/telemetry"
      Req.Test.json(conn, answer)
    end)

    assert %{cpu: 0.5, cores: 8, memory_total: nil, working: [agent], more: 3} =
             LinkedTelemetry.read("annex")

    assert %{name: "Plan check", harness: :claude, slug: "plan", cpu: 0.2, rss: 5} = agent
    assert agent.session_id == "plan"
  end
end
