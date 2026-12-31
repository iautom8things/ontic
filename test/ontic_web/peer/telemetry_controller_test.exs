defmodule OnticWeb.Peer.TelemetryControllerTest do
  # What a linked machine learns of who works here: only of the domains the link serves.
  use OnticWeb.ConnCase, async: true, group: :logins

  @moduletag :web_platform
  @moduletag spec: "ontic.web.shell.req.host_telemetry"

  alias Ontic.{Domains, FleetStub, Instances, Projects, ToolsHelpers}
  alias Ontic.Ops.HostTelemetry
  alias Ontic.Ops.HostTelemetry.{History, Working}
  alias OnticWeb.{LinkedTelemetry, MachineStrip}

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

  defp call(status \\ 200, key \\ "operator", query \\ "") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, :get, "/peer/v1/operator/telemetry" <> query)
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

  describe "the history" do
    @describetag spec: "ontic.platform.host_history"

    test "crosses to one that asks for it, with nothing of the other domain's agents", %{
      pm: pm,
      triage: triage
    } do
      {:ok, shed} = Projects.create(:owner, %{slug: "shed", name: "Shed", domain: :personal})

      session =
        &ToolsHelpers.session!(pm, Map.merge(%{turn: 0, harness: :claude, kind: :helper}, &1))

      plan = session.(%{project_id: triage.id, domain: :work, title: "Plan check"})
      seeds = session.(%{project_id: shed.id, domain: :work, title: "Seed list"})
      at_work!([plan, seeds])

      link!(["work"])
      refute is_map_key(call(), "history")
      assert %{"history" => history} = answer = call(200, "operator", "?since=0")
      assert %{"domains" => ["work"], "names" => [%{"name" => "Plan check"}]} = history

      assert [%{"agents" => [[id, _cpu, 1_073_741_824]]} = column] = history["columns"]
      assert id == plan.id
      assert column |> Map.keys() |> Enum.sort() == ~w(agents load slot state telemetry)
      refute inspect(answer) =~ "Seed"
      refute inspect(answer) =~ seeds.id

      link!(["work", "personal"])
      assert %{"history" => %{"columns" => [column]}} = call(200, "operator", "?since=0")
      assert [_, _] = column["agents"]

      assert %{"history" => %{"columns" => [_]}} =
               call(200, "operator", "?since=#{column["slot"]}")

      refute is_map_key(call(200, "operator", "?since=odd"), "history")
    end

    test "is the same whether one agent or three are left out", %{pm: pm, triage: triage} do
      {:ok, shed} = Projects.create(:owner, %{slug: "shed", name: "Shed", domain: :personal})

      session =
        &ToolsHelpers.session!(pm, %{turn: 0, harness: :claude, kind: :helper, project_id: &1})

      plan = session.(triage.id)
      [one, two, three] = for _ <- 1..3, do: session.(shed.id)
      link!(["work"])

      # The time and the load of this machine go on between the two.
      answer = fn sessions ->
        at_work!(sessions)
        answer = call(200, "operator", "?since=0")
        stop_supervised!(HostTelemetry)
        assert [%{"agents" => [_plan]}] = answer["history"]["columns"]
        update_in(answer, ["history", "columns", Access.all()], &Map.drop(&1, ["slot", "load"]))
      end

      assert answer.([plan, one]) == answer.([plan, one, two, three])
    end

    test "is on the other side what it was here, but for who may not be known there" do
      reading =
        Map.merge(HostTelemetry.unknown(), %{cpu: 0.95, memory_total: 100, memory_free: 40})

      agent =
        &%{
          session_id: &1,
          # A thread opens under an id of its own, not its session's.
          slug: "thread-" <> &1,
          name: &1,
          harness: :claude,
          model: nil,
          domain: &2,
          cpu: &3,
          rss: &4
        }

      working = [agent.("plan", :work, 0.2, 9), agent.("seeds", :personal, 0.5, 4)]
      # Held by that machine, though the figure is just below the limit.
      load = %{ratio: 2.99, band: :hot}

      here =
        History.new()
        |> History.add(7, reading, working, 1_000, load)
        |> History.add(8, reading, nil, 1_000, load)

      sent = fn domains, since ->
        here |> LinkedTelemetry.history_json(domains, since) |> Jason.encode!() |> Jason.decode!()
      end

      answers = start_supervised!({Agent, fn -> nil end})

      FleetStub.online!("annex", %{}, fn conn ->
        Req.Test.json(conn, %{"telemetry" => %{}, "history" => Agent.get(answers, & &1)})
      end)

      ask = fn json, allowed ->
        Agent.update(answers, fn _before -> json end)
        Ontic.Fleet.Store.update("annex", &Map.put(&1, :allowed_domains, allowed))
        {_reading, history} = LinkedTelemetry.read("annex", 0)
        history
      end

      both = [:work, :personal]
      there = ask.(sent.(both, 0), both)
      assert [%{slot: 8, agents: nil}, %{slot: 7} = column] = there.columns
      assert column.tones == %{cpu: :stuck, memory: :quiet, disk: :quiet}
      assert column.agents == Enum.at(here.columns, 1).agents
      assert there.names == here.names

      work = ask.(sent.([:work], 0), both)
      assert work.domains == [:work]
      assert Map.keys(work.names) == ["plan"]
      assert Map.keys(Enum.at(work.columns, 1).agents) == ["plan"]

      # The side that asks holds the same wall, whatever it was sent.
      assert ask.(sent.(both, 0), [:work]) == work

      # What is new, or all to one whose slot this clock has not reached.
      assert [%{"slot" => 8}] = sent.(both, 8)["columns"]
      assert [_, _] = sent.(both, 99)["columns"]

      # Nonsense is left out alone.
      odd = %{
        "columns" => [
          %{"slot" => 5, "agents" => [["x", 7, "y"], "z"], "load" => "high"},
          %{"slot" => -1},
          3
        ]
      }

      assert [%{slot: 5, agents: agents, load: nil}] = ask.(odd, both).columns
      assert agents == %{}
      assert ask.(nil, both) == nil
    end
  end

  test "an agent of no domain crosses only over a link that serves both" do
    nobodys = [%{name: "Chief", domain: nil}]
    assert LinkedTelemetry.shared(nobodys, [:work]) == []
    assert LinkedTelemetry.shared(nobodys, []) == []
    assert LinkedTelemetry.shared(nobodys, [:work, :personal]) == nobodys
  end

  @tag spec: ["ontic.web.shell.req.machine_strip", "ontic.web.threads.req.lineage"]
  test "a machine's line in the sidebar counts the same ones, helpers too, by the same names",
       %{pm: pm, triage: triage} do
    session =
      &ToolsHelpers.session!(pm, Map.merge(%{turn: 0, harness: :claude, domain: :work}, &1))

    chat = session.(%{status: :idle})
    helper = &session.(Map.merge(%{kind: :helper, parent_session_id: chat.id}, &1))
    council = %{council_id: Ecto.UUID.generate(), council_topic: "Which plan?"}
    judge = helper.(Map.merge(council, %{council_role: "Judge", council_position: 0}))
    other = helper.(Map.merge(council, %{council_position: 1, domain: :personal}))
    worker = session.(%{kind: :worker, ticket_ref: "cove-7", project_id: triage.id})

    row = %Ontic.Workers.Worker{
      ticket_ref: "cove-7",
      ticket_id: "cove-7",
      title: "Count the coves",
      project_id: triage.id,
      domain: :work,
      board: "/tmp/cove",
      repo: "/tmp/cove",
      queued_at: DateTime.utc_now(),
      status: :started
    }

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "A fixture", fn _change ->
        {:ok, Ontic.Repo.insert!(row)}
      end)

    helper.(%{status: :idle, title: "Answered"})

    working = at_work!([chat, judge, other, worker])

    assert working |> Enum.map(& &1.name) |> Enum.sort() == [
             "Count the coves",
             "Judge",
             "Which plan?"
           ]

    rows = Enum.flat_map(OnticWeb.Live.Shell.threads(), &elem(&1, 1))
    assert %{online: [here]} = MachineStrip.machines(rows, [], [], nil)
    assert %{running: 3, blocked: 0, stuck: 0} = here

    # The filter keeps the row that they hang under, and Lineage has the same names.
    assert parent = Enum.find(rows, &(&1.slug == pm.slug))
    assert Enum.map(parent.helpers, & &1.title) == ["Judge", "Which plan?", "Answered"]

    FleetStub.online!("annex", %{})

    there = fn domains ->
      snapshot = OnticWeb.Peer.ReadController.build_snapshot(DateTime.utc_now(), :all, domains)
      snapshot = snapshot |> Jason.encode!() |> Jason.decode!()
      Ontic.Fleet.Store.update("annex", &Map.put(&1, :snapshot, snapshot))
      peers = [%{name: "annex", enabled: true, status: :online}]
      agents = Enum.filter(Ontic.Fleet.Remote.agents(), &(&1.instance == "annex"))
      assert %{online: [_here, annex]} = MachineStrip.machines([], agents, peers, nil)
      annex.running
    end

    assert there.(:all) == 3
    # A link for work counts what it may know.
    assert there.(:work) == 2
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
      "working_count" => 6
    }

    assert LinkedTelemetry.read("annex") == nil

    FleetStub.online!("annex", %{}, fn conn ->
      assert conn.request_path == "/peer/v1/operator/telemetry"
      Req.Test.json(conn, answer)
    end)

    assert {%{cpu: 0.5, cores: 8, memory_total: nil, working: [agent], more: 2}, nil} =
             LinkedTelemetry.read("annex")

    assert %{name: "Plan check", harness: :claude, slug: "plan", cpu: 0.2, rss: 5} = agent
    assert agent.session_id == "plan"
  end
end
