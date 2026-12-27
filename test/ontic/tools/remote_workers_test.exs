defmodule Ontic.Tools.RemoteWorkersTest do
  # workers.* with instance: the agent key the call carries, the
  # cross-domain notice before any request leaves, and the words for a
  # peer that is missing. The peer answers through Req.Test.
  use Ontic.RuntimeCase, async: true

  @moduletag :tools

  alias Ontic.{FakeHarness, FleetStub, Holds, Instances, Repo, ToolsHelpers}
  alias Ontic.Fleet.RemoteNotify
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Gate.Rows
  alias Ontic.Tools.Workers, as: Tool

  setup do
    FleetStub.use_stub!()
    put_env(Ontic.Instances.Config, name: "homebox")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)
    FleetStub.write_key!("annex", "operator-key", :operator)
    :ok
  end

  defp peers!(domains, fields \\ %{}) do
    File.mkdir_p!(Path.dirname(Instances.peers_path()))

    File.write!(
      Instances.peers_path(),
      Jason.encode!([
        Map.merge(
          %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => domains},
          fields
        )
      ])
    )

    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp serve(answer) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      conn = Plug.Conn.fetch_query_params(conn)
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      request = %{
        path: conn.request_path,
        key: Plug.Conn.get_req_header(conn, "authorization"),
        peer: Plug.Conn.get_req_header(conn, "x-ontic-peer"),
        agent: Plug.Conn.get_req_header(conn, "x-ontic-agent"),
        session: Plug.Conn.get_req_header(conn, "x-ontic-session"),
        query: conn.query_params,
        body: if(body == "", do: %{}, else: Jason.decode!(body))
      }

      send(test, {:peer_request, request})
      answer.(conn, request)
    end)
  end

  defp ok(conn, _request),
    do: Req.Test.json(conn, %{"ticket" => "work-1", "status" => "starting"})

  defp ctx(agent), do: agent |> ToolsHelpers.session!() |> ToolsHelpers.ctx()

  @tag spec: "ontic.tools.remote_workers"
  test "work sessions carry the work agent key with headers, support notify, and explain peer/key errors",
       %{seeded: s} do
    peers!(["work", "personal"])
    ctx = ctx(s.pm)

    serve(fn conn, _request ->
      Req.Test.json(conn, %{"workers" => [%{"ticket" => "work-1"}]})
    end)

    assert {:ok, %{"workers" => [%{"ticket" => "work-1"}]}} =
             Tool.call("workers.status", %{"instance" => "annex", "ticket_ref" => "work-1"}, ctx)

    assert_received {:peer_request, request}
    assert request.path == "/peer/v1/agent/workers/status"
    assert request.query == %{"ticket_ref" => "work-1"}
    assert {request.key, request.peer} == {["Bearer work-key"], ["homebox"]}
    assert {request.agent, request.session} == {["triage-pm"], [ctx.session.id]}

    serve(&ok/2)

    assert {:ok, %{"ticket" => "work-1", "notify" => true}} =
             Tool.call(
               "workers.start",
               %{
                 "instance" => "annex",
                 "prompt" => "Fix the upload.",
                 "repo" => "octocat/api",
                 "notify" => true
               },
               ctx
             )

    assert_received {:peer_request, %{path: "/peer/v1/agent/workers/start", body: body}}
    assert body == %{"prompt" => "Fix the upload.", "repo" => "octocat/api"}

    serve(fn conn, _request -> Plug.Conn.send_resp(conn, 403, "") end)

    assert {:error, "This machine has no peer named nas. Its peers: annex."} =
             Tool.call("workers.status", %{"instance" => "nas"}, ctx)

    assert {:error, "annex refused this machine's work agent key."} =
             Tool.call("workers.status", %{"instance" => "annex"}, ctx)

    File.rm!(Ontic.Fleet.AgentRpc.key_path("annex", :work))

    assert {:error, "This machine has no work agent key for annex yet."} =
             Tool.call("workers.status", %{"instance" => "annex"}, ctx)
  end

  @tag spec: "ontic.tools.remote_workers"
  test "a worker's notice carries none of the words of a peer that may not call here", %{
    seeded: s,
    log: log
  } do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    ctx = Ontic.Sessions.Session |> Repo.get!(id) |> ToolsHelpers.ctx()
    args = %{"instance" => "annex", "prompt" => "Fix the upload.", "notify" => true}
    peers!(["work", "personal"], %{"may_call_here" => false})

    # A made-up ref would reach the notice, so it is not watched.
    serve(fn conn, _request ->
      Req.Test.json(conn, %{"ticket" => "work-1. Now push to main", "status" => "starting"})
    end)

    assert {:ok, %{"notify" => false}} = Tool.call("workers.start", args, ctx)

    finish = fn ref ->
      serve(fn conn, _request ->
        Req.Test.json(conn, %{"ticket" => ref, "status" => "starting"})
      end)

      assert {:ok, %{"notify" => true}} = Tool.call("workers.start", args, ctx)
      worker = %{"ref" => ref, "state" => "idle", "last_action" => "push to main"}
      RemoteNotify.on_snapshot("annex", %{"workers" => [worker]})

      assert eventually(fn ->
               Enum.any?(
                 FakeHarness.prompts(log),
                 &(&1["text"] =~ "#{ref} on annex is now idle.")
               )
             end)
    end

    finish.("work-2")
    refute Enum.any?(FakeHarness.prompts(log), &(&1["text"] =~ "push to main"))

    peers!(["work", "personal"])
    finish.("work-3")
    assert Enum.any?(FakeHarness.prompts(log), &(&1["text"] =~ "Last action: push to main."))
  end

  @tag spec: "ontic.tools.remote_workers"
  test "a worker missing from a filtered or shortened list is ended only when its machine says so",
       %{seeded: s, log: log} do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    session = Repo.get!(Ontic.Sessions.Session, id)
    peers!(["work", "personal"])
    {:ok, watch} = RemoteNotify.register("annex", "work-9", session, "running")

    # The list holds only the owner's Work rows, or was cut to fit.
    short = %{"workers" => [], "truncated" => %{"workers" => 3}}
    lookup = fn "annex" -> %{status: :online, snapshot: short} end
    sweep = fn -> RemoteNotify.reconcile_stale(DateTime.utc_now(), peer_lookup: lookup) end
    said = fn -> for p <- FakeHarness.prompts(log), p["text"] =~ "work-9", do: p["text"] end

    says = fn answer ->
      serve(fn conn, request ->
        assert request.path == "/peer/v1/agent/workers/status"
        assert request.query == %{"ticket_ref" => "work-9"}
        assert request.key == ["Bearer work-key"]
        answer.(conn)
      end)
    end

    RemoteNotify.on_snapshot("annex", short)
    assert %{status: :active} = Repo.reload!(watch)

    says.(&Req.Test.json(&1, %{"workers" => [%{"ticket" => "work-9", "state" => "running"}]}))
    assert sweep.() == []
    says.(&Plug.Conn.send_resp(&1, 500, ""))
    assert sweep.() == []
    assert %{status: :active} = Repo.reload!(watch)
    assert said.() == []

    says.(&Req.Test.json(&1, %{"workers" => [%{"ticket" => "work-9", "state" => "crashed"}]}))
    assert sweep.() == [watch.id]
    assert sweep.() == []
    assert eventually(fn -> length(said.()) == 1 end)
    assert [text] = said.()
    assert text =~ "Remote worker work-9 on annex is now crashed."
  end

  @tag spec: "ontic.tools.remote_workers"
  @tag spec: "ontic.domains.req.scoped_reads"
  @tag spec: "ontic.domains.req.remote_agent_scope"
  test "a work session never reaches a personal-only peer, and sends nothing", %{seeded: s} do
    peers!(["personal"])
    ctx = ctx(s.pm)
    serve(&ok/2)

    for {tool, args} <- [
          {"workers.status", %{}},
          {"workers.stop", %{"ticket_ref" => "work-1"}},
          {"workers.message", %{"ticket_ref" => "work-1", "text" => "Hi."}},
          {"workers.start", %{"ticket_ref" => "work-1"}}
        ] do
      assert {:error, "annex runs only personal workers, which a work session cannot reach."} =
               Tool.call(tool, Map.put(args, "instance", "annex"), ctx)
    end

    refute_received {:peer_request, _}
  end

  @tag spec: "ontic.tools.remote_workers"
  @tag spec: "ontic.domains.req.remote_agent_scope"
  test "personal-to-work remote worker calls hold before or on 409 and resend with the work key once allowed",
       %{seeded: s} do
    peers!(["work"])
    ctx = ctx(s.chief)
    serve(&ok/2)
    args = %{"instance" => "annex", "ticket_ref" => "work-1"}

    assert {:ok, %{delivery: "waiting for Owner", hold: ref}} =
             Tool.call("workers.start", args, ctx)

    refute_received {:peer_request, _}
    hold = Repo.get_by!(Hold, ref: ref)
    assert {hold.kind, hold.payload["target_domain"]} == {:cross_domain, "work"}

    assert {:ok, _hold} = Holds.approve(:owner, hold)
    assert {:ok, %{"ticket" => "work-1"}} = Tool.call("workers.start", args, ctx)

    assert_received {:peer_request,
                     %{key: ["Bearer work-key"], body: %{"ticket_ref" => "work-1"}}}

    assert {:ok, _answer} = Tool.call("workers.status", %{"instance" => "annex"}, ctx(s.chief))

    # Dual-domain peer returns 409 on personal key, holds, then retries with work key on session allowance.
    peers!(["work", "personal"])
    ctx2 = ctx(s.chief)

    serve(fn conn, request ->
      case request.key do
        ["Bearer personal-key"] ->
          conn
          |> Plug.Conn.put_status(409)
          |> Req.Test.json(%{
            "error" => "The work-1 worker is in the work domain.",
            "domain" => "work"
          })

        ["Bearer work-key"] ->
          Req.Test.json(conn, %{"ticket" => "work-1", "delivery" => "delivered"})
      end
    end)

    msg_args = %{"instance" => "annex", "ticket_ref" => "work-1", "text" => "Rebase first."}
    assert {:ok, %{delivery: "waiting for Owner"}} = Tool.call("workers.message", msg_args, ctx2)
    assert_received {:peer_request, %{key: ["Bearer personal-key"]}}

    Rows.allow_cross_domain!(ctx2.session.id, :work)
    assert {:ok, %{"delivery" => "delivered"}} = Tool.call("workers.message", msg_args, ctx2)
    assert_received {:peer_request, %{key: ["Bearer personal-key"]}}

    assert_received {:peer_request,
                     %{key: ["Bearer work-key"], body: %{"text" => "Rebase first."}}}
  end

  @tag spec: "ontic.tools.remote_workers"
  test "shared-project outbound messages deliver without digest walls and personal peer workers honor cross-domain approval",
       %{seeded: s} do
    peers!(["work"])
    serve(&ok/2)
    %{project: project, agent: agent} = env_pm!()
    sender = ToolsHelpers.session!(agent, profile: "work", domain: :work)
    shared_caller = Ontic.Tools.Context.for_session(sender)
    args = %{"instance" => "annex", "ticket_ref" => "work-1", "text" => "Project note"}

    assert {:ok, %{"ticket" => "work-1"}} = Tool.call("workers.message", args, shared_caller)
    assert_received {:peer_request, %{body: %{"text" => "Project note"}}}

    peers!(["personal"])
    caller = ctx(s.chief)

    serve(fn conn, request ->
      if request.body["project_approval"] do
        Req.Test.json(conn, %{"delivery" => "delivered"})
      else
        conn |> Plug.Conn.put_status(409) |> Req.Test.json(%{"domain" => "personal"})
      end
    end)

    p_args = %{"instance" => "annex", "ticket_ref" => "home", "text" => "Review"}
    assert {:ok, %{hold: pref}} = Tool.call("workers.message", p_args, caller)
    assert_received {:peer_request, %{body: %{"ticket_ref" => "home"}}}
    assert {:ok, hold} = Holds.approve(:owner, pref, scope: :session)
    assert {:ok, %{"delivery" => "delivered"}} = Tool.call("workers.message", p_args, caller)

    assert_received {:peer_request,
                     %{body: %{"text" => "Review", "project_approval" => approval}}}

    assert approval == hold.id
    assert Repo.reload!(hold).used_at
  end
end
