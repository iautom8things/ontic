defmodule Ontic.Fleet.RemoteTest do
  # What this machine reads of its peers from their snapshots, and the
  # decisions it sends them. Its fleet, topic and Req stub are this test's own.
  use Ontic.DataCase, async: true

  @moduletag :attention

  alias Ontic.{Attention, FleetStub}
  alias Ontic.Fleet.{Remote, Store}

  setup do
    FleetStub.use_stub!()
    :ok
  end

  defp put_snapshot!(name, fields \\ %{}) do
    FleetStub.peer!(name, Map.merge(%{status: :online, snapshot: FleetStub.snapshot()}, fields))
  end

  test "a peer's waiting items join Home's rows from its snapshot, and its own snapshot leaves them out" do
    put_snapshot!("annex")

    state = Attention.state()
    ids = for row <- state.rows, row.source == :peer, do: row.id

    assert ids --
             [
               "peer-annex--ask-h-7",
               "peer-annex--hold-h-8",
               "peer-annex--card-c1",
               "peer-annex--hold-h-9",
               "peer-annex--item-r1"
             ] == []

    assert length(ids) == 5

    row = Attention.row(state, "peer-annex--item-r1")

    assert %{kind: :report, action: :thumbs_up, data: %{instance: "annex", remote_id: "item-r1"}} =
             row

    refute Attention.down?(state, row)
    assert Attention.row(state, "peer-annex--card-c1").data.high?

    assert Enum.all?(Attention.state(fleet: false).rows, &(&1.source != :peer))

    # Out of reach, the rows stay, down.
    Store.update("annex", &%{&1 | status: :offline})
    state = Attention.state()
    assert Enum.all?(for(r <- state.rows, r.source == :peer, do: r), &Attention.down?(state, &1))
  end

  @tag spec: "ontic.workers.req.flow_lines"
  test "a peer's flow brings its goal and steps, and an older peer's reads with neither" do
    flow = %{"id" => "f1", "title" => "Audit", "status" => "running", "domain" => "work"}
    step = %{"name" => "Read the log", "goal" => "List the slowest."}
    new = Map.merge(flow, %{"goal" => "Find slow queries.", "steps" => [step]})
    put_snapshot!("annex", %{snapshot: Map.put(FleetStub.snapshot(), "flows", [new])})
    put_snapshot!("oldbox", %{snapshot: Map.put(FleetStub.snapshot(), "flows", [flow])})

    flows = Map.new(Remote.flows(), &{&1.instance, &1})
    assert %{goal: "Find slow queries.", steps: [^step]} = flows["annex"]
    assert %{goal: nil, steps: []} = flows["oldbox"]
  end

  @tag spec: "ontic.attention.remote_home_actions"
  test "a settled kind's detail reads into meta, and an older snapshot's into an empty map" do
    detail = %{
      "ref" => "annex-7k2",
      "board" => "annex",
      "link" => "javascript:alert(1)",
      "project_slug" => "annex",
      "chat_slug" => ""
    }

    bw = %{"id" => "bw-1", "group" => "decide", "kind" => "bw", "title" => "Ship it"}
    current = Map.merge(bw, %{"detail" => detail, "digest" => Remote.digest(detail)})

    snapshot = fn waiting, version ->
      Map.merge(FleetStub.snapshot(), %{"waiting" => waiting, "protocol_version" => version})
    end

    version = Ontic.Fleet.Protocol.version()
    put_snapshot!("annex", %{snapshot: snapshot.([current], version)})
    put_snapshot!("airbox", %{snapshot: snapshot.([bw], nil)})

    [new] = for r <- Remote.rows(), r.data.instance == "annex", do: r
    assert new.data.meta == %{ref: "annex-7k2", board: "annex", project_slug: "annex"}
    assert new.data.home_actions?
    assert Remote.offered(new) == ["remove_flag"]

    # It asks its PM while it can.
    can = Map.put(detail, "ask", true)
    asked = Map.put(detail, "asked_at", "2026-12-30T12:00:00Z")

    for {detail, offered} <- [
          {can, ["remove_flag", "ask_question"]},
          {asked, ["remove_flag"]}
        ] do
      item = Map.merge(bw, %{"detail" => detail, "digest" => Remote.digest(detail)})
      put_snapshot!("annex", %{snapshot: snapshot.([item], version)})
      assert [row] = for(r <- Remote.rows(), r.data.instance == "annex", do: r)
      assert Remote.offered(row) == offered
    end

    [old] = for r <- Remote.rows(), r.data.instance == "airbox", do: r
    assert old.data.meta == %{}
    refute old.data.home_actions?
    assert Remote.offered(old) == []
  end

  @tag spec: "ontic.web.shell.req.federated_views"
  test "threads that share a name wait by their own session, and an older snapshot's idle one is open" do
    agent = &Map.merge(%{"slug" => &1, "name" => "Chat", "session_id" => "s-" <> &1}, &2)

    put_snapshot!("annex", %{
      snapshot: %{
        "waiting" => [
          %{
            "id" => "h1",
            "group" => "decide",
            "kind" => "ask",
            "who" => "Chat",
            "session_id" => "s-a",
            "detail" => %{"hold" => %{"ref" => "h-1", "kind" => "ask", "payload" => %{}}}
          }
        ],
        "agents" => [
          agent.("a", %{"presence" => "idle"}),
          agent.("b", %{"presence" => "idle"}),
          agent.("c", %{"presence" => "off"}),
          agent.("d", %{"presence" => "off", "open" => true}),
          agent.("chief-of-staff", %{"presence" => "idle", "open" => false})
        ]
      }
    })

    assert [
             {"a", :waiting, 1, true},
             {"b", :idle, 0, true},
             {"c", :off, 0, false},
             {"d", :off, 0, true},
             {"chief-of-staff", :idle, 0, false}
           ] = for(a <- Remote.agents(), do: {a.slug, a.presence, a.waiting, a.open})
  end

  @tag spec: "ontic.access.req.peer_read_api"
  test "who started a thread and what is below it read as unknown from an older Ontic" do
    agent = %{"slug" => "a", "presence" => "idle", "open" => true}

    sent = %{
      "started_by" => "agent",
      "starter_name" => "Triage",
      "parent_thread_slug" => "p",
      "owner_last_wrote_at" => "2026-12-09T09:00:00.000000Z",
      "unread_reply" => true,
      "no_answer" => true,
      "failed" => true,
      "helpers" => [
        %{
          "id" => "h1",
          "title" => "Read the report",
          "label" => "Codex",
          "harness" => "codex",
          "presence" => "working",
          "council" => %{"id" => "c1", "topic" => "Which report?"}
        },
        %{"id" => "h2", "label" => "Claude", "presence" => "idle"},
        "not a helper"
      ]
    }

    put_snapshot!("annex", %{snapshot: %{"agents" => [agent], "protocol_version" => nil}})

    assert [
             %{
               open: true,
               started_by: nil,
               parent_slug: nil,
               unread_reply?: nil,
               no_answer?: false,
               failed?: false
             } = old
           ] =
             Remote.agents()

    assert {old.helpers, old.completed_24h, old.completed_3h, old.completed_7d} ==
             {[], nil, nil, nil}

    version = Ontic.Fleet.Protocol.version()

    put_snapshot!("annex", %{
      snapshot: %{"agents" => [Map.merge(agent, sent)], "protocol_version" => version}
    })

    assert [%{started_by: :agent, starter_name: "Triage", parent_slug: "p"} = new] =
             Remote.agents()

    assert new.owner_last_wrote_at == ~U[2026-12-09 09:00:00.000000Z] and new.unread_reply?
    assert new.no_answer? and new.failed?
    assert {new.completed_24h, new.completed_7d} == {0, 0}

    for {parts, read} <- [
          {[0, 0, 0, 0, 0, 2, 0, 1], [0, 0, 0, 0, 0, 2, 0, 1]},
          {[1, 2], nil},
          {[0, 0, 0, 0, 0, 0, 0, "3"], nil},
          {[0, 0, 0, 0, 0, 0, 0, -3], nil}
        ] do
      counts = Map.merge(agent, %{"completed_24h" => 3, "completed_3h" => parts})
      put_snapshot!("annex", %{snapshot: %{"agents" => [counts], "protocol_version" => version}})
      assert [%{completed_24h: 3, completed_3h: ^read}] = Remote.agents()
    end

    put_snapshot!("annex", %{
      snapshot: %{"agents" => [Map.merge(agent, sent)], "protocol_version" => version}
    })

    assert [%{id: "h1", key: "annex--h1", harness: :codex, presence: :working} = helper] =
             new.helpers

    assert helper.council == %{id: "c1", topic: "Which report?"}
  end

  @tag spec: "ontic.web.shell.req.federated_views"
  test "a peer's agents, workers, projects and search hits read from its snapshot" do
    put_snapshot!("annex", %{allowed_domains: [:work]})

    # The Triage PM raised three waiting items, so it waits, though its
    # session sent working; bw-ev4's agent reads as its running worker.
    assert [
             %{key: "annex--triage-pm", presence: :waiting, waiting: 3, harness: :claude},
             %{key: "annex--bw-ev4", presence: :working, label: "Fix the tunnel", ref: "bw-ev4"}
           ] = Remote.live_agents()

    assert [%{key: "annex--bw-ev4", state: "running", stage: :working, cap: 4, domain: :work}] =
             Remote.workers()

    assert [%{key: "annex--support-triage", path: "/instances/annex/projects/support-triage"}] =
             Remote.projects()

    assert %{threads: [_], workers: [], projects: [_]} = Remote.search("tri")
    # A worker's agent holds its thread, so it is listed once, by its ticket's title.
    assert %{threads: [%{label: "Fix the tunnel"}], workers: [], projects: []} =
             Remote.search("tunnel")

    # Whole words or the start of one, each of them, and never a part of one.
    assert %{threads: [%{label: "Fix the tunnel"}]} = Remote.search("ev4 tunn")
    assert %{threads: [], workers: [], projects: []} = Remote.search("unnel")
    assert %{threads: [], workers: [], projects: []} = Remote.search("tunnel wombat")

    refute Remote.in_focus?(:work, :personal)
    assert Remote.in_focus?(nil, :personal)
  end

  @tag spec: "ontic.attention.federated_home"
  @tag spec: "ontic.workers.federated_list"
  test "a row or worker the peer sent bare wears its agent's stored mark from the same snapshot" do
    put_snapshot!("annex")

    # The stub's waiting items name Triage PM and its worker names bw-ev4,
    # with no pick of their own; the agents list holds both picks.
    triage = Remote.mark_of(%{"shape" => 2, "hue" => 3})
    tunnel = Remote.mark_of(%{"shape" => 7, "hue" => 5})

    assert [%{mark: ^tunnel}] = Remote.workers()

    picks = for %{who: %{name: "Triage PM", pick: pick}} <- Remote.rows(), uniq: true, do: pick
    assert picks == [triage]

    # Only what names no agent keeps its neutral tile.
    assert %{who: %{tile: :mcpd}} = Enum.find(Remote.rows(), &(&1.kind == :card))

    snapshot =
      FleetStub.snapshot()
      |> Map.put("agents", [])
      |> Map.update!("workers", fn [w] -> [Map.put(w, "mark", nil)] end)

    put_snapshot!("annex", %{snapshot: snapshot})
    assert [%{mark: :template}] = Remote.workers()
    assert Enum.all?(Remote.rows(), &is_nil(&1.who[:pick]))
  end

  @tag spec: "ontic.attention.remote_approvals"
  test "a decision goes to the peer once, with an idempotency key, and each answer maps to words" do
    test = self()

    FleetStub.online!("annex", FleetStub.snapshot(), fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:posted, conn.request_path, Jason.decode!(body)})

      case conn.request_path do
        "/peer/v1/operator/approvals/ask/ask-h-7" ->
          Req.Test.json(conn, %{"outcome" => "decided"})

        "/peer/v1/operator/approvals/tool_hold/hold-h-8" ->
          Req.Test.json(conn, %{"outcome" => "already"})

        "/peer/v1/operator/approvals/card/card-c1" ->
          Req.Test.transport_error(conn, :timeout)

        _missing ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    assert {:ok, "decided"} =
             Remote.decide_approval("annex", {:ask, "ask-h-7"}, decision: "allow_once")

    assert_receive {:posted, _path, %{"decision" => "allow_once", "idempotency_key" => key}}
    assert {:ok, _uuid} = Ecto.UUID.cast(key)

    assert {:ok, "already"} =
             Remote.decide_approval("annex", {:tool_hold, "hold-h-8"}, decision: "approve")

    assert {:error, :timeout} =
             Remote.decide_approval("annex", {:card, "card-c1"}, decision: "approve")

    assert {:error, :updating} =
             Remote.decide_approval("annex", {:report, "item-r1"}, decision: "thumbs_up")

    assert {:error, :offline} =
             Remote.decide_approval("nobody", {:ask, "ask-h-7"}, decision: "deny")
  end

  @tag spec: ["ontic.web.shell.req.prs_federation", "ontic.web.shell.req.fleet_queue"]
  test "pr_watches/1 and outbox_summaries/1 normalize peer snapshots and operate_pr_watch/3 posts operator RPCs" do
    test = self()
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    snap =
      FleetStub.snapshot()
      |> Map.put("pr_watches", [
        %{
          "id" => "pw-1",
          "repo_slug" => "northwind/cedar",
          "pr_number" => 501,
          "domain" => "work",
          "project" => "cedar",
          "target_kind" => "agent",
          "target_ref" => "a1",
          "target_name" => "Cedar PM",
          "status" => "active",
          "checks_state" => "failure",
          "review_state" => "review_required",
          "mergeable" => "mergeable",
          "required_failed" => 1,
          "required_passed" => 4,
          "has_error" => false,
          "last_checked_at" => now,
          "state_changed_at" => now,
          "times" => %{"checks_failed" => now, "running" => "soon"}
        },
        %{
          "id" => "pw-2",
          "repo_slug" => "northwind/cedar",
          "pr_number" => 501,
          "domain" => "work",
          "project" => "cedar",
          "target_kind" => "worker",
          "target_ref" => "bw-501",
          "target_name" => "Fix 501",
          "status" => "active",
          "checks_state" => "failure",
          "has_error" => true,
          "last_checked_at" => now
        }
      ])
      |> Map.put("outbox_summary", %{
        "queued" => 2,
        "parked" => 1,
        "failed" => 1,
        "expired" => 0,
        "oldest_queued_at" => now
      })

    FleetStub.online!("annex", snap, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:pr_rpc, conn.request_path, Jason.decode!(body)})

      case conn.request_path do
        "/peer/v1/operator/pr_watches/check_now" ->
          Req.Test.json(conn, %{"status" => "queued", "watch_id" => "pw-1"})

        "/peer/v1/operator/pr_watches/stop" ->
          Req.Test.json(conn, %{"status" => "stopped", "watch_id" => "pw-1"})

        "/peer/v1/operator/pr_watches/watch" ->
          Req.Test.transport_error(conn, :timeout)

        _ ->
          Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    [group] = Remote.pr_watches()
    assert group.instance == "annex"
    assert group.down == false
    assert group.domain == :work
    assert group.repo_slug == "northwind/cedar"
    assert group.pr_number == 501
    assert group.checks_state == :failure
    assert group.has_error == true
    assert length(group.watches) == 2
    # The second comes as from an older Ontic, which sends no times.
    assert Enum.map(group.watches, & &1.times) |> Enum.sort() == [%{}, %{"checks_failed" => now}]

    assert %{"annex" => %{queued: 2, parked: 1, failed: 1, expired: 0}} =
             Remote.outbox_summaries()

    assert {:ok, %{"status" => "queued"}} =
             Remote.operate_pr_watch("annex", :check_now, %{"watch_id" => "pw-1"})

    assert_receive {:pr_rpc, "/peer/v1/operator/pr_watches/check_now", %{"watch_id" => "pw-1"}}

    assert {:ok, %{"status" => "stopped"}} =
             Remote.operate_pr_watch("annex", :stop, %{"watch_id" => "pw-1"})

    assert {:error, :timeout} =
             Remote.operate_pr_watch("annex", :watch, %{
               "repo" => "northwind/cedar",
               "number" => 99
             })

    assert {:error, :offline} = Remote.operate_pr_watch("nobody", :stop, %{"watch_id" => "pw-1"})

    Store.update("annex", &%{&1 | status: :offline})
    assert [%{down: true}] = Remote.pr_watches()
  end

  @tag spec: "ontic.web.shell.req.fleet_parity"
  test "peer_build/1, parity/2, and flows/1 normalize peer builds and active flows with backward-compatible defaults" do
    local = %{sha: "99283b6b", version: "0.1.0"}

    current_peer = %{
      name: "annex",
      enabled: true,
      status: :online,
      allowed_domains: [:work],
      snapshot: %{
        "build" => %{"sha" => "99283b6b8da1", "version" => "0.1.0"},
        "flows" => [
          %{
            "id" => "fl-1",
            "title" => "Audit UI",
            "domain" => "work",
            "project" => "ontic",
            "mode" => "fan_out_join",
            "status" => "running",
            "current_stage" => 1,
            "stages_total" => 2,
            "steps_total" => 3,
            "steps_completed" => 2,
            "steps_running" => 1,
            "steps_failed" => 0
          }
        ]
      }
    }

    behind_peer = %{
      name: "sparebox",
      enabled: true,
      status: :online,
      allowed_domains: [:work],
      snapshot: %{"build" => %{"sha" => "1122aabb", "version" => "0.1.0"}}
    }

    older_peer = %{
      name: "airbox",
      enabled: true,
      status: :online,
      allowed_domains: [:personal],
      snapshot: %{"waiting" => []}
    }

    offline_peer = %{behind_peer | status: :offline}
    disabled_peer = %{behind_peer | enabled: false}

    assert Remote.peer_build(current_peer) == %{sha: "99283b6b8da1", version: "0.1.0"}
    assert Remote.peer_build(older_peer) == nil

    assert Remote.parity(current_peer, local) == :current
    assert Remote.parity(local, current_peer) == :current
    assert Remote.parity(behind_peer, local) == :behind
    assert Remote.parity(behind_peer, %{sha: "99283b6b", version: "0.0.9"}) == :newer
    assert Remote.parity(behind_peer, %{sha: "99283b6b", version: "0.2.0"}) == :behind
    assert Remote.parity(behind_peer, %{sha: "99283b6b", version: nil}) == :behind
    assert Remote.parity(older_peer, local) == :unknown
    assert Remote.parity(offline_peer, local) == :unknown
    assert Remote.parity(disabled_peer, local) == :unknown
    assert Remote.parity(behind_peer, %{sha: "dev"}) == :unknown
    assert Remote.parity(behind_peer, nil) == :unknown

    assert [
             %{
               id: "fl-1",
               key: "annex--fl-1",
               instance: "annex",
               title: "Audit UI",
               mode: :fan_out_join,
               status: :running,
               current_stage: 1,
               stages_total: 2,
               steps_total: 3,
               steps_completed: 2,
               steps_running: 1,
               project: "ontic",
               domain: :work,
               down: false
             }
           ] = Remote.flows([current_peer, behind_peer, older_peer])

    assert Remote.flows(older_peer) == []
  end
end
