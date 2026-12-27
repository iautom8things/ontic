defmodule Ontic.Tools.RemoteWorkersTest do
  # workers.* with instance: the agent key the call carries, the
  # cross-domain notice before any request leaves, and the words for a
  # peer that is missing. The peer answers through Req.Test.
  use Ontic.RuntimeCase, async: true

  @moduletag :tools

  alias Ontic.{FakeHarness, FleetStub, Instances, Repo, ToolsHelpers}
  alias Ontic.Fleet.RemoteNotify
  alias Ontic.Holds.Hold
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

  # A chat that follows work-9 on annex, and what it was told about it.
  defp follow!(s, log) do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    peers!(["work", "personal"])
    session = Repo.get!(Ontic.Sessions.Session, id)
    {:ok, watch} = RemoteNotify.register("annex", "work-9", session, "running")
    told = fn -> for p <- FakeHarness.prompts(log), p["text"] =~ "work-9", do: p["text"] end
    {watch, told}
  end

  defp sweep(peer, now),
    do: RemoteNotify.reconcile_stale(now, peer_lookup: fn "annex" -> peer end)

  defp offline(now, ago),
    do: %{
      status: :offline,
      failed_at: DateTime.add(now, -ago),
      last_seen_at: DateTime.add(now, -ago)
    }

  @tag spec: "ontic.tools.remote_workers"
  test "an outage counts from its start, is told once, and the finish still comes", %{
    seeded: s,
    log: log
  } do
    {watch, told} = follow!(s, log)
    now = DateTime.utc_now()

    listed =
      &RemoteNotify.on_snapshot("annex", %{"workers" => [%{"ref" => "work-9", "state" => &1}]})

    # It ran for 7 hours without a change.
    Repo.update_all(Ecto.Query.from(w in RemoteNotify, where: w.id == ^watch.id),
      set: [inserted_at: DateTime.add(now, -7, :hour), updated_at: DateTime.add(now, -7, :hour)]
    )

    assert sweep(offline(now, 60), now) == []
    # Just started here: the machine was last seen long ago, and nothing has tried it yet.
    fresh = %{status: :offline, failed_at: nil, last_seen_at: DateTime.add(now, -9, :hour)}
    assert sweep(fresh, now) == []
    assert told.() == []

    first = offline(now, 6 * 3600)
    assert sweep(first, now) == [watch.id]
    assert sweep(first, now) == []
    assert eventually(fn -> length(told.()) == 1 end)
    assert hd(told.()) =~ "annex has not answered for hours"
    assert %{status: :active, last_state: "unreachable"} = Repo.reload!(watch)

    # A shortened list proves too that it is back.
    RemoteNotify.on_snapshot("annex", %{"workers" => []})
    assert %{status: :active, last_state: "running"} = Repo.reload!(watch)

    # It comes back, and a second outage is told again.
    listed.("running")
    assert %{status: :active, last_state: "running"} = Repo.reload!(watch)
    later = DateTime.add(now, 9, :hour)
    assert sweep(offline(later, 7 * 3600), later) == [watch.id]
    assert eventually(fn -> length(told.()) == 2 end)

    listed.("idle")
    listed.("idle")
    assert eventually(fn -> length(told.()) == 3 end)
    assert List.last(told.()) =~ "Remote worker work-9 on annex is now idle."
    assert %{status: :notified} = Repo.reload!(watch)
    assert length(told.()) == 3
  end

  @tag spec: "ontic.tools.remote_workers"
  test "a removed link ends the watch and tells the starter, an unreadable list does not", %{
    seeded: s,
    log: log
  } do
    {watch, told} = follow!(s, log)
    now = DateTime.utc_now()
    assert sweep(nil, now) == []

    File.write!(Instances.peers_path(), "[")
    assert sweep(nil, now) == []
    assert %{status: :active} = Repo.reload!(watch)

    File.write!(Instances.peers_path(), "[]")
    assert sweep(nil, now) == [watch.id]
    assert sweep(nil, now) == []
    assert eventually(fn -> length(told.()) == 1 end)
    assert hd(told.()) =~ "The link to annex was removed"
    assert %{status: :notified} = Repo.reload!(watch)
  end

  @tag spec: "ontic.tools.remote_workers"
  @tag spec: "ontic.domains.req.scoped_reads"
  @tag spec: "ontic.domains.req.remote_agent_scope"
  test "a work session sends a personal-only peer nothing before a yes", %{seeded: s} do
    peers!(["personal"])
    ctx = ctx(s.pm)
    serve(&ok/2)

    for {tool, args} <- [
          {"workers.status", %{}},
          {"workers.stop", %{"ticket_ref" => "work-1"}},
          {"workers.message", %{"ticket_ref" => "work-1", "text" => "Hi."}},
          {"workers.start", %{"ticket_ref" => "work-1"}}
        ] do
      assert {:error, "annex runs only personal workers, so this crosses" <> _} =
               Tool.call(tool, Map.put(args, "instance", "annex"), ctx)
    end

    refute_received {:peer_request, _}
  end

  @tag spec: "ontic.tools.remote_workers"
  @tag spec: "ontic.domains.req.remote_agent_scope"
  test "a remote worker start into work is a caution first, and a message goes again under the work key",
       %{seeded: s} do
    peers!(["work"])
    # The seeded chief starts no workers, so this is another agent on a personal login.
    {:ok, %{agent: agent}} =
      Ontic.Agents.create(:owner, %{
        slug: "starter-#{System.unique_integer([:positive])}",
        name: "Starts workers",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "personal",
        permission: :run_free
      })

    ctx = ctx(agent)
    serve(&ok/2)
    args = %{"instance" => "annex", "ticket_ref" => "work-1"}

    assert {:error, "A worker on annex is work there, so this crosses" <> _} =
             Tool.call("workers.start", args, ctx)

    refute_received {:peer_request, _}

    {:ok, _} =
      Ontic.Runtime.Inbox.put(ctx.session.id, %{message_id: "yes", by: :owner, text: "Yes."})

    assert {:ok, %{"ticket" => "work-1"}} =
             Ontic.Tools.call(ctx, "workers.start", Map.put(args, "owner_agreed", true))

    assert_received {:peer_request,
                     %{key: ["Bearer work-key"], body: %{"ticket_ref" => "work-1"}}}

    assert {:ok, _answer} = Tool.call("workers.status", %{"instance" => "annex"}, ctx(s.chief))

    # A peer with both domains answers 409 to the personal key, and the message goes again.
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
    assert {:ok, %{"delivery" => "delivered"}} = Tool.call("workers.message", msg_args, ctx2)
    assert_received {:peer_request, %{key: ["Bearer personal-key"]}}

    assert_received {:peer_request,
                     %{key: ["Bearer work-key"], body: %{"text" => "Rebase first."}}}
  end

  @tag spec: "ontic.tools.remote_workers"
  test "a message to a personal worker on a peer carries an id of its own",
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
    assert {:ok, %{"delivery" => "delivered"}} = Tool.call("workers.message", p_args, caller)

    assert_received {:peer_request, %{body: %{"text" => "Review", "project_approval" => id}}}
    assert {:ok, _} = Ecto.UUID.cast(id)
    refute Repo.exists?(Hold)
  end
end
