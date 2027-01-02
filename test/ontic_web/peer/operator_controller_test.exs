defmodule OnticWeb.Peer.OperatorControllerTest do
  # The owner's decisions sent from another of their machines: only the
  # operator key may send one, the ledger names the machine, and a repeated
  # or late request never decides twice.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform

  import Ecto.Query, only: [from: 2]
  import Ontic.RuntimeCase, only: [eventually: 1]

  alias Ontic.{Agents, Attention, FleetStub, Holds, Ledger, NativeRestore, Repo, UpdaterStub}
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Holds.Hold
  alias Ontic.Projects
  alias Ontic.Updates.Machine
  alias OnticWeb.Peer.{OperatorController, ReadController}

  setup do
    FleetStub.use_stub!()
    FleetStub.write_key!("homebox", "operator-key")
    FleetStub.link!("homebox")
    FleetStub.write_key!("homebox", "work-key", :agent_work)
    FleetStub.write_key!("homebox", "personal-key", :agent_personal)

    session = Ontic.ToolsHelpers.session!(Agents.get("triage-pm"))
    n = System.unique_integer([:positive]) + 900_000

    {:ok, {_change, hold}} =
      Ledger.transact({:system, :test}, "A held call", fn _change ->
        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: Hold.ref(n),
           kind: :tool,
           tool: "Bash",
           target: "rm -rf tmp/cache",
           payload: %{"command" => "rm -rf tmp/cache"},
           status: :pending,
           agent_id: session.agent_id,
           session_id: session.id
         })}
      end)

    %{hold: hold}
  end

  defp send_decision(key, path, body) do
    build_conn()
    |> put_req_header("x-ontic-peer", "homebox")
    |> put_req_header("authorization", "Bearer " <> key)
    |> put_req_header("content-type", "application/json")
    |> dispatch(OnticWeb.AgentEndpoint, :post, path, Jason.encode!(body))
  end

  defp approve_path(hold), do: "/peer/v1/operator/approvals/tool_hold/hold-#{hold.ref}"

  # The digest of the hold's detail, as this machine's snapshot sends it.
  defp digest(hold) do
    row = Attention.row(Attention.state(fleet: false), "hold-" <> hold.ref)
    Remote.digest(OperatorController.detail(row))
  end

  defp restore_request(item) do
    id = "item-#{item.id}"
    row = Attention.row(Attention.state(fleet: false), id)
    path = "/peer/v1/operator/approvals/agent_changed/#{id}"
    body = %{"decision" => "restore", "digest" => Remote.digest(OperatorController.detail(row))}
    {path, body}
  end

  @tag spec: ["ontic.attention.remote_home_actions", "ontic.agents.first_tap"]
  test "a peer restores Run free at once and only once" do
    item = NativeRestore.change!()
    {path, body} = restore_request(item)

    body = Map.put(body, "idempotency_key", Ecto.UUID.generate())

    for _tap <- 1..2 do
      assert %{"outcome" => "decided"} =
               json_response(send_decision("operator-key", path, body), 200)
    end

    assert %{n: 3, harness: :codex, permission: :run_free} = NativeRestore.current()
    assert Ontic.Pending.get(item.id).status == :settled
  end

  @tag spec: "ontic.attention.remote_approvals"
  test "an agent's peer key gets 403 and decides nothing", %{hold: hold} do
    body = %{"idempotency_key" => Ecto.UUID.generate(), "decision" => "approve"}

    for key <- ["work-key", "personal-key"] do
      assert send_decision(key, approve_path(hold), body).status == 403
    end

    assert %Hold{status: :pending} = Holds.get(hold.ref)
  end

  @tag spec: "ontic.attention.remote_approvals"
  test "the operator key decides once as the owner on that machine, and a repeat answers the first outcome",
       %{hold: hold} do
    key = Ecto.UUID.generate()
    body = %{"idempotency_key" => key, "decision" => "approve", "digest" => digest(hold)}

    conn = send_decision("operator-key", approve_path(hold), body)
    assert json_response(conn, 200) == %{"outcome" => "decided"}
    assert %Hold{status: :approved} = Holds.get(hold.ref)

    change =
      Repo.one(
        from c in Ledger.Change,
          where: c.reason == ^"Approved #{hold.ref}",
          select: %{kind: c.actor_kind, id: c.actor_id}
      )

    assert change == %{kind: :owner, id: "peer:homebox"}

    # The same key answers from the cache and runs nothing again.
    assert json_response(send_decision("operator-key", approve_path(hold), body), 200) ==
             %{"outcome" => "decided"}

    assert Store.idem_get({:operator, "homebox", key})

    # A new key past the cache finds the hold decided and answers already.
    retry = %{body | "idempotency_key" => Ecto.UUID.generate()}

    assert json_response(send_decision("operator-key", approve_path(hold), retry), 200) ==
             %{"outcome" => "already"}

    assert Repo.aggregate(
             from(c in Ledger.Change, where: c.reason == ^"Approved #{hold.ref}"),
             :count
           ) ==
             1
  end

  # No poller runs here, so this machine's mcpd answers nothing.
  @tag spec: ["ontic.attention.remote_approvals", "ontic.outbox.deny_reaches_agent"]
  test "a No to a draft needs no mcpd, an Approve does", %{hold: hold} do
    {:ok, _} =
      Ledger.transact({:system, :test}, "A live draft", fn _change ->
        fields = [
          kind: :draft,
          backend: "mcpd",
          card_state: :live,
          tool: "slack_post_message",
          payload: %{"kind" => "slack_reply", "body" => "It ships tonight."}
        ]

        {:ok, Repo.update_all(from(h in Hold, where: h.id == ^hold.id), set: fields)}
      end)

    path = "/peer/v1/operator/approvals/draft/hold-#{hold.ref}"

    decide = fn decision ->
      body = %{
        "idempotency_key" => Ecto.UUID.generate(),
        "decision" => decision,
        "digest" => digest(hold)
      }

      send_decision("operator-key", path, body)
    end

    assert json_response(decide.("approve"), 409) == %{"error" => "no_mcpd"}
    assert Holds.get(hold.ref).status == :pending

    assert json_response(decide.("deny"), 200) == %{"outcome" => "decided"}
    assert %Hold{status: :denied, card_state: :live} = Holds.get(hold.ref)
  end

  @tag spec: "ontic.attention.remote_approvals"
  test "the snapshot carries a hold's detail and digest, and an approval on another rendering runs nothing",
       %{hold: hold} do
    item =
      Enum.find(ReadController.build_snapshot()["waiting"], &(&1["id"] == "hold-" <> hold.ref))

    assert item["detail"]["hold"]["payload"]["command"] == "rm -rf tmp/cache"
    assert item["digest"] == digest(hold)
    # The other machine stands it in the thread of the session that raised it.
    assert item["session_id"] == hold.session_id

    stale = %{
      "idempotency_key" => Ecto.UUID.generate(),
      "decision" => "approve",
      "digest" => "seen-before-it-changed"
    }

    assert %{"error" => "It changed since you saw it." <> _} =
             json_response(send_decision("operator-key", approve_path(hold), stale), 409)

    assert %Hold{status: :pending} = Holds.get(hold.ref)

    # Deny needs no digest: it is safe on any rendering.
    deny = %{"idempotency_key" => Ecto.UUID.generate(), "decision" => "deny"}
    assert json_response(send_decision("operator-key", approve_path(hold), deny), 200)
    assert %Hold{status: :denied} = Holds.get(hold.ref)
  end

  @tag spec: "ontic.runtime.own_servers.linked"
  test "Allow in this thread from another machine needs a hold that offers it and the digest", %{
    hold: hold
  } do
    decide = fn hold, digest ->
      body = %{
        "idempotency_key" => Ecto.UUID.generate(),
        "decision" => "allow_session",
        "digest" => digest
      }

      send_decision("operator-key", approve_path(hold), body)
    end

    assert json_response(decide.(hold, digest(hold)), 422)

    changes = [
      tool: "mcp__mail__send",
      payload: %{
        "command" => "send on mail",
        "own_server" => "mail",
        "own_source" => "user",
        "own_setup" => "as-mail"
      }
    ]

    {:ok, {_change, own}} =
      Ledger.transact({:system, :test}, "One of the owner's servers", fn _change ->
        {:ok, hold |> Ecto.Changeset.change(changes) |> Repo.update!()}
      end)

    assert json_response(decide.(own, "seen-before-it-changed"), 409)

    # Its session is not live, so there is no thread to allow it in.
    assert %{"error" => "Its session has ended." <> _} =
             json_response(decide.(own, digest(own)), 409)

    alias Ontic.Runtime.Gate.Rows
    :ok = Ontic.OwnServers.set(:owner, :all, true)
    row = %{pid: self(), mode: :ask, own_holder: {:thread, Ecto.UUID.generate()}}
    :ok = Rows.open(own.session_id, row)

    # Nobody can say how it is set up.
    assert %{"error" => "Ontic could not read how mail is set up" <> _} =
             json_response(decide.(own, digest(own)), 409)

    setup = %{own_sources: %{"mail" => "user"}, own_same: %{{"mail", "user"} => "as-mail"}}
    :ok = Rows.update(own.session_id, &Map.merge(&1, setup))
    assert json_response(decide.(own, digest(own)), 200) == %{"outcome" => "decided"}
    assert Rows.server_allowed?(Rows.get(own.session_id), "mail", "user")
    assert %Hold{status: :approved, result: "Allowed in this thread."} = Holds.get(own.ref)
  end

  @tag spec: ["ontic.attention.remote_approvals", "ontic.web.shell.req.prs_federation"]
  test "operator PR watch endpoints enforce operator auth, domain scope, and start/check_now/stop" do
    alias Ontic.PrWatcher.Watch, as: PrWatch

    Ontic.TestEnv.put(:github_accounts, %{work: "work-gh", personal: "personal-gh"})
    FleetStub.write_key!("annex", "annex-op-key")
    FleetStub.write_key!("annex", "annex-work-key", :agent_work)
    FleetStub.write_key!("annex", "annex-personal-key", :agent_personal)
    FleetStub.link!("annex")

    send_annex = fn key, path, body ->
      build_conn()
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header("authorization", "Bearer " <> key)
      |> put_req_header("content-type", "application/json")
      |> dispatch(OnticWeb.AgentEndpoint, :post, path, Jason.encode!(body))
    end

    pm = Agents.get("triage-pm")
    u = System.unique_integer([:positive])

    {:ok, tracked_project} =
      Ontic.Projects.create(:owner, %{
        name: "Cedar Tracked #{u}",
        slug: "cedar-tracked-#{u}",
        domain: :work
      })

    {:ok, _} =
      Ledger.transact({:system, :test}, "Bind repo key", fn _ ->
        {:ok,
         Repo.update_all(
           from(p in Ontic.Projects.Project, where: p.id == ^tracked_project.id),
           set: [repo_key: "northwind/cedar"]
         )}
      end)

    now = DateTime.utc_now()

    work_pr =
      Repo.insert!(%PrWatch{
        repo_slug: "northwind/cedar",
        pr_number: 811,
        domain: :work,
        target_kind: :agent,
        target_ref: pm.id,
        status: :active,
        checks_state: :pending,
        wake_on: PrWatch.default_wake_on(),
        expires_at: DateTime.add(now, 3600, :second)
      })

    personal_pr =
      Repo.insert!(%PrWatch{
        repo_slug: "octocat/ontic",
        pr_number: 812,
        domain: :personal,
        target_kind: :agent,
        target_ref: pm.id,
        status: :active,
        checks_state: :pending,
        wake_on: PrWatch.default_wake_on(),
        expires_at: DateTime.add(now, 3600, :second)
      })

    # Agent keys are rejected with 403.
    for key <- ["annex-work-key", "annex-personal-key"] do
      assert send_annex.(key, "/peer/v1/operator/pr_watches/stop", %{"watch_id" => work_pr.id}).status ==
               403
    end

    # Restrict annex peer to work domain only -> personal PR watch is forbidden (403).
    path = Ontic.Instances.peers_path()

    File.write!(
      path,
      Jason.encode!([
        %{name: "annex", ssh_target: "me@annex", ssh_key_path: "/k", allowed_domains: ["work"]}
      ])
    )

    File.chmod!(path, 0o600)

    assert send_annex.("annex-op-key", "/peer/v1/operator/pr_watches/stop", %{
             "watch_id" => personal_pr.id
           }).status == 403

    assert Repo.get!(PrWatch, personal_pr.id).status == :active

    # Starting a personal PR watch from a work-only peer is also forbidden (403).
    assert send_annex.("annex-op-key", "/peer/v1/operator/pr_watches/watch", %{
             "repo" => "octocat/ontic",
             "number" => 814,
             "target_kind" => "agent",
             "target_ref" => pm.id
           }).status == 403

    # Operator key can check_now and stop work-domain PR watches.
    check_resp =
      send_annex.("annex-op-key", "/peer/v1/operator/pr_watches/check_now", %{
        "watch_id" => work_pr.id
      })

    assert %{"status" => "queued", "watch_id" => id} = json_response(check_resp, 200)
    assert id == work_pr.id

    stop_resp =
      send_annex.("annex-op-key", "/peer/v1/operator/pr_watches/stop", %{
        "watch_id" => work_pr.id
      })

    assert %{"status" => "stopped", "watch_id" => ^id} = json_response(stop_resp, 200)
    assert Repo.get!(PrWatch, work_pr.id).status == :stopped

    # Operator key can start a PR watch on the peer.
    watch_resp =
      send_annex.("annex-op-key", "/peer/v1/operator/pr_watches/watch", %{
        "repo" => "northwind/cedar",
        "number" => 813,
        "target_kind" => "agent",
        "target_ref" => pm.id,
        "wake_on" => ["checks_failed"]
      })

    assert %{"status" => "watching", "repo_slug" => "northwind/cedar", "pr_number" => 813} =
             json_response(watch_resp, 200)

    # Direct router pipeline check confirming :peer_operator rejects unauthenticated requests.
    unauth_conn =
      build_conn(:post, "/peer/v1/operator/pr_watches/stop")
      |> OnticWeb.AgentRouter.require_peer_operator([])

    assert unauth_conn.status == 401
    assert unauth_conn.halted
  end

  describe "a project's lead" do
    setup do
      serves!(["work", "personal"])

      {:ok, project} = Projects.create(:owner, %{name: "Ash", domain: :work})
      %{project: project}
    end

    defp serves!(domains) do
      entry = %{
        name: "homebox",
        ssh_target: "me@homebox",
        ssh_key_path: "/dev/null",
        allowed_domains: domains
      }

      File.write!(Ontic.Instances.peers_path(), Jason.encode!([entry]))
    end

    @tag spec: "ontic.attention.remote_approvals"
    test "an older Ontic that asks this machine to take a lead is told it cannot", ctx do
      # It reads a 404 with no "error" as a machine that has no such route.
      body = %{repo: "owner/ash", seen: nil}
      conn = send_decision("operator-key", "/peer/v1/operator/lead", body)
      assert conn.status == 404
      assert Jason.decode!(conn.resp_body) == %{"errors" => %{"detail" => "Not Found"}}
      assert Projects.get(ctx.project.id, as: :owner).lead_agent_id == nil
    end

    @tag spec: "ontic.agents.lead_chat"
    test "the owner makes a thread here the lead, and no other kind of thread can be", ctx do
      lead = &send_decision("operator-key", "/peer/v1/operator/threads/#{&1}/lead", %{}).status
      {:ok, _agent} = Projects.Lead.ensure(:owner, ctx.project)

      {:ok, thread} =
        Ontic.Threads.create(Projects.get(ctx.project.id, as: :owner), %{title: "Ash lead"})

      {:ok, alone} = Ontic.Threads.create_standalone(%{title: "Alone"})
      assert lead.(alone.id) == 422
      assert lead.("triage-pm") == 422
      serves!(["personal"])
      assert lead.(thread.id) == 403
      serves!(["work", "personal"])
      assert Projects.get(ctx.project.id, as: :owner).lead_thread_id == nil

      assert lead.(thread.id) == 200
      project = Projects.get(ctx.project.id, as: :owner)
      assert %{target: {:thread, id}} = Projects.Lead.chat(project)
      assert id == thread.id

      rows = ReadController.build_snapshot()["agents"]

      assert [%{"slug" => ^id}] =
               for(r <- rows, r["lead"] && r["project_slug"] == project.slug, do: r)
    end
  end

  describe "this machine's updates" do
    setup do
      dir = UpdaterStub.install!(Map.merge(UpdaterStub.approval(), UpdaterStub.failure()))
      assert eventually(fn -> Machine.status() != nil end)
      %{dir: dir}
    end

    defp ask_updater(path, body, key \\ "operator-key") do
      conn = send_decision(key, "/peer/v1/operator" <> path, body)
      {conn.status, Jason.decode!(conn.resp_body)}
    end

    # This machine as the other one keeps it, after the trip through JSON.
    defp updating_peer do
      snapshot = ReadController.build_snapshot() |> Jason.encode!() |> Jason.decode!()

      %{
        enabled: true,
        name: "annex",
        status: :online,
        allowed_domains: [:personal],
        snapshot: snapshot
      }
    end

    @tag spec: "ontic.web.shell.req.linked_updates"
    test "the snapshot carries what the updater says, and only the operator key asks it", %{
      dir: dir
    } do
      assert Remote.updates(updating_peer()) == Machine.status()
      assert {403, _} = ask_updater("/updates", %{ask: "now"}, "personal-key")
      assert {422, _} = ask_updater("/updates", %{ask: "status"})
      assert {422, _} = ask_updater("/updates", %{ask: "approve", commit: "--now"})
      assert {422, _} = ask_updater("/updates", %{ask: "pause", hours: "--now"})

      assert {200, %{"runs" => %{"version" => "0.2.50"}}} =
               ask_updater("/updates", %{ask: "pause"})

      assert {200, _} = ask_updater("/updates", %{ask: "pause", hours: 0})
      assert UpdaterStub.asked(dir) == ["pause 24", "pause"]
    end

    @tag spec: "ontic.web.shell.req.update_everywhere"
    test "a tap there on this machine's row tries a build again that failed here", %{dir: dir} do
      skipped = %{waiting: %{why: "skipped", text: "0.2.51 is skipped: it did not start."}}
      UpdaterStub.says!(dir, "status", Map.merge(UpdaterStub.failure(), skipped))
      Machine.ask()
      assert eventually(fn -> match?(%{why: :skipped}, Machine.status().waiting) end)

      assert {200, _} = ask_updater("/updates", %{ask: "now"})
      assert UpdaterStub.asked(dir) == ["now"]
    end

    @tag spec: "ontic.access.req.manages_machine"
    test "a link with both domains that does not manage this machine approves no build", %{
      dir: dir
    } do
      path = Ontic.Instances.peers_path()
      [entry] = path |> File.read!() |> Jason.decode!()
      File.write!(path, Jason.encode!([Map.put(entry, "whole_machine", false)]))
      File.chmod!(path, 0o600)

      body = %{idempotency_key: Ecto.UUID.generate(), decision: "approve"}
      approval = "/approvals/update_approval/update-" <> UpdaterStub.commit()
      words = "Approve updates on #{Ontic.Instances.name()}."

      assert {403, %{"error" => ^words}} = ask_updater(approval, body)
      assert {403, %{"error" => ^words}} = ask_updater("/updates", %{ask: "now"})
      assert UpdaterStub.asked(dir) == []
    end

    @tag spec: ["ontic.attention.machine_updates", "ontic.web.shell.req.linked_updates"]
    test "Home there approves the build that waits here and clears the failure", %{dir: dir} do
      rows = Map.new(Remote.rows([updating_peer()]), &{&1.kind, &1})
      approval = rows.update_approval
      assert approval.data.update.waiting.files == ["bin/ontic-fetch", "packaging/build.py"]
      assert Remote.offered(approval) == ["approve"]
      assert Remote.offered(rows.update_failed) == ["mark_handled"]

      decide = fn row, decision ->
        ask_updater("/approvals/#{row.kind}/#{row.data.remote_id}", %{
          idempotency_key: Ecto.UUID.generate(),
          decision: decision,
          digest: row.data.digest
        })
      end

      assert {200, %{"outcome" => "decided"}} = decide.(rows.update_failed, "mark_handled")
      UpdaterStub.says!(dir, "approve", %{work: "waiting"})
      assert {200, %{"outcome" => "decided"}} = decide.(approval, "approve")
      assert UpdaterStub.asked(dir) == ["approve " <> UpdaterStub.commit()]
      # A second tap, or one on a card from before a newer build, is no mistake.
      assert {200, %{"outcome" => "decided"}} = decide.(approval, "approve")
      assert length(UpdaterStub.asked(dir)) == 1

      assert Enum.filter(
               Remote.rows([updating_peer()]),
               &(&1.kind in [:update_approval, :update_failed])
             ) ==
               []
    end
  end
end
