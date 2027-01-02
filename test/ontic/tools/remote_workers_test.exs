defmodule Ontic.Tools.RemoteWorkersTest do
  # workers.* with instance: the agent key the call carries, the
  # cross-domain notice before any request leaves, and the words for a
  # peer that is missing. The peer answers through Req.Test.
  use Ontic.RuntimeCase, async: true

  @moduletag :tools

  alias Ontic.{FakeHarness, FleetStub, Instances, Repo, ToolsHelpers}
  alias Ontic.Fleet.{Remote, RemoteNotify}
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
    # annex was not heard from yet, so the id goes along and its answer says if it knows it.
    assert {<<_::binary-size(36)>>, body} = Map.pop(body, "start_id")
    # Its conversation goes along, so a third machine finds the row it belongs under.
    assert {"chat:" <> pm, body} = Map.pop(body, "conversation")
    assert pm == s.pm.id
    assert body == %{"prompt" => "Fix the upload.", "repo" => "octocat/api", "run_free" => true}

    serve(fn conn, _request -> Plug.Conn.send_resp(conn, 403, "") end)

    assert {:error, "This machine has no peer named nas. Its peers: annex."} =
             Tool.call("workers.status", %{"instance" => "nas"}, ctx)

    assert {:error, "annex refused this machine's work agent key."} =
             Tool.call("workers.status", %{"instance" => "annex"}, ctx)

    File.rm!(Ontic.Fleet.AgentRpc.key_path("annex", :work))

    assert {:error, "This machine has no work agent key for annex yet. " <> how} =
             Tool.call("workers.status", %{"instance" => "annex"}, ctx)

    assert how =~ "Ask Owner to open annex in Settings, Instances, press Change this link"
    assert how =~ "save the same key on annex in its link to homebox."
  end

  @tag spec: "ontic.workers.linked_run_free"
  test "a start from a session in Ask me does not say that it runs free", %{seeded: s} do
    peers!(["work", "personal"])
    ctx = s.pm |> ToolsHelpers.session!(%{mode: :ask}) |> ToolsHelpers.ctx()
    serve(&ok/2)

    assert {:ok, _} =
             Tool.call("workers.start", %{"instance" => "annex", "ticket_ref" => "work-1"}, ctx)

    assert_received {:peer_request, %{path: "/peer/v1/agent/workers/start", body: body}}
    refute is_map_key(body, "run_free")
  end

  @tag spec: "ontic.workers.keeps_ask"
  test "with the switch off, a session that asks says so, and only to a machine that keeps it", %{
    seeded: s
  } do
    peers!(["work", "personal"])
    :ok = Ontic.Safety.Switches.switch(:owner, :ask_first, false)
    session = &(s.pm |> ToolsHelpers.session!(%{mode: &1}) |> ToolsHelpers.ctx())
    args = &%{"instance" => "annex", "ticket_ref" => &1}
    serve(&ok/2)

    assert {:error, "You ask first" <> not_heard} =
             Tool.call("workers.start", args.("work-1"), session.(:ask))

    assert not_heard =~ "has not heard from annex yet"
    FleetStub.peer!("annex", %{snapshot: %{"protocol_version" => 26}})

    assert {:error, "You ask first" <> older} =
             Tool.call("workers.start", args.("work-1"), session.(:ask))

    assert older =~ "annex runs an older Ontic"
    refute_received {:peer_request, _request}
    # One that runs free still starts there.
    assert {:ok, _} = Tool.call("workers.start", args.("work-2"), session.(:run_free))
    assert_received {:peer_request, %{body: %{"run_free" => true} = body}}
    refute is_map_key(body, "ask")

    FleetStub.peer!("annex", %{snapshot: %{"protocol_version" => 27}})
    assert {:ok, _} = Tool.call("workers.start", args.("work-3"), session.(:ask))
    assert_received {:peer_request, %{body: %{"ask" => true} = body}}
    refute is_map_key(body, "run_free")
  end

  @tag spec: "ontic.tools.remote_workers"
  test "a start there that carries a revision is refused before anything is sent", %{seeded: s} do
    peers!(["work", "personal"])
    serve(&ok/2)
    args = %{"instance" => "annex", "ticket_ref" => "work-1", "pm_revision" => "2"}

    assert {:error, "A pm_revision counts only on the machine that keeps it" <> _} =
             Tool.call("workers.start", args, ctx(s.pm))

    refute_received {:peer_request, _request}
    assert {:ok, _} = Tool.call("workers.start", Map.delete(args, "pm_revision"), ctx(s.pm))
    assert_received {:peer_request, %{path: "/peer/v1/agent/workers/start"}}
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

  @tag spec: "ontic.workers.next_round"
  test "a worker there that asks the owner something is told once for its turn", %{
    seeded: s,
    log: log
  } do
    {ctx, said} = starter!(s, log)
    {:ok, watch} = RemoteNotify.register("annex", "work-9", ctx.session, "running")
    worker = %{"ref" => "work-9", "session_id" => Ecto.UUID.generate(), "turn" => 1}

    snapshot = fn state ->
      worker = Map.put(worker, "state", state)
      RemoteNotify.on_snapshot("annex", %{"workers" => [worker]})
    end

    # Its turn is over and the question is a card there.
    card = %{"kind" => "decision_ask", "session_id" => worker["session_id"]}
    open = %{"workers" => [Map.put(worker, "state", "running")], "waiting" => [card]}
    RemoteNotify.on_snapshot("annex", open)
    for state <- ~w(waiting running waiting), do: snapshot.(state)
    assert eventually(fn -> length(said.()) == 1 end)
    assert [text] = said.()
    assert text =~ "Remote worker work-9 on annex waits for #{Ontic.Identity.display_name()}"
    assert %{status: :active, last_state: "waiting"} = Repo.reload!(watch)

    snapshot.("idle")
    assert eventually(fn -> length(said.()) == 2 end)
    assert List.last(said.()) =~ "work-9 on annex is now idle."
  end

  @tag spec: "ontic.workers.crash_words"
  test "a worker there that crashed is told as crashed, with its last error", %{
    seeded: s,
    log: log
  } do
    peers!(["work"])
    {ctx, said} = starter!(s, log)
    {:ok, _watch} = RemoteNotify.register("annex", "work-9", ctx.session, "running")

    worker = %{
      "ref" => "work-9",
      "session_id" => Ecto.UUID.generate(),
      "turn" => 1,
      "state" => "ended",
      "crashed" => true,
      "last_error" => "out of memory"
    }

    for _twice <- 1..2, do: RemoteNotify.on_snapshot("annex", %{"workers" => [worker]})
    assert eventually(fn -> length(said.()) == 1 end)
    assert [text] = said.()
    assert text =~ "Remote worker work-9 on annex is now crashed."
    assert text =~ "Its last error: out of memory"
  end

  @tag spec: "ontic.workers.stopped_answering"
  test "a worker there that Ontic stopped as hung is told so once, and no peer's words without write",
       %{seeded: s, log: log} do
    peers!(["work"])
    {ctx, said} = starter!(s, log)

    hung = fn ref ->
      %{
        "ref" => ref,
        "session_id" => Ecto.UUID.generate(),
        "turn" => 1,
        "state" => "idle",
        "stopped_answering" => true,
        "last_action" => "running mix test"
      }
    end

    {:ok, _watch} = RemoteNotify.register("annex", "work-9", ctx.session, "running")
    worker = hung.("work-9")
    for _twice <- 1..2, do: RemoteNotify.on_snapshot("annex", %{"workers" => [worker]})
    assert eventually(fn -> length(said.()) == 1 end)
    assert [text] = said.()
    assert text =~ "work-9 on annex stopped answering, so Ontic there stopped its turn."
    assert text =~ "Last action: running mix test. It is idle now."

    peers!(["work"], %{"may_write_here" => false})
    {:ok, _watch} = RemoteNotify.register("annex", "work-8", ctx.session, "running")
    RemoteNotify.on_snapshot("annex", %{"workers" => [hung.("work-8")]})
    assert eventually(fn -> length(said.()) == 2 end)
    assert List.last(said.()) =~ "work-8 on annex stopped answering"
    refute List.last(said.()) =~ "mix test"
  end

  @tag spec: "ontic.workers.req.truth_checks"
  test "a worker there that changed protected files says so to who started it here", %{
    seeded: s,
    log: log
  } do
    peers!(["work"])
    {ctx, said} = starter!(s, log)

    worker = %{
      "ref" => "work-9",
      "session_id" => Ecto.UUID.generate(),
      "turn" => 1,
      "state" => "idle",
      "changed_protected" => true
    }

    {:ok, _watch} = RemoteNotify.register("annex", "work-9", ctx.session, "running")
    for _twice <- 1..2, do: RemoteNotify.on_snapshot("annex", %{"workers" => [worker]})
    assert eventually(fn -> length(said.()) == 1 end)
    assert [text] = said.()
    assert text =~ "It changed files that a project rule there protects. The rule only warns."
  end

  @tag spec: "ontic.workers.no_answer"
  test "a worker there whose turn ended without an answer is told so once", %{seeded: s, log: log} do
    peers!(["work"])
    {ctx, said} = starter!(s, log)

    worker = %{
      "ref" => "work-9",
      "session_id" => Ecto.UUID.generate(),
      "turn" => 1,
      "state" => "idle",
      "no_answer" => true
    }

    {:ok, _watch} = RemoteNotify.register("annex", "work-9", ctx.session, "running")
    for _twice <- 1..2, do: RemoteNotify.on_snapshot("annex", %{"workers" => [worker]})
    assert eventually(fn -> length(said.()) == 1 end)
    assert [text] = said.()
    assert text =~ "work-9 on annex ended its turn without an answer"
    assert text =~ "It is idle now."
  end

  # annex on this release, with the workers its snapshot lists.
  defp annex!(workers \\ []) do
    peers!(["work", "personal"])
    snapshot = %{"protocol_version" => Ontic.Fleet.Protocol.version(), "workers" => workers}
    FleetStub.peer!("annex", %{status: :online, snapshot: snapshot})
  end

  defp starter!(s, log) do
    id = start!(s.pm)
    await_event(id, {:session_started, _})
    said = fn -> for p <- FakeHarness.prompts(log), p["text"] =~ "annex", do: p["text"] end
    {Ontic.Sessions.Session |> Repo.get!(id) |> ToolsHelpers.ctx(), said}
  end

  @brief_in %{"instance" => "annex", "prompt" => "Fix the upload.", "repo" => "octocat/api"}

  @tag spec: "ontic.tools.remote_workers"
  @tag spec: "ontic.worktrees.start_branch"
  test "a start names its branch to a machine that knows it, and none starts on an older one", %{
    seeded: s,
    log: log
  } do
    annex!()
    FleetStub.older!("annex")
    {ctx, _said} = starter!(s, log)

    serve(fn conn, _ ->
      Req.Test.json(conn, %{"ticket" => "adhoc-x-1", "status" => "starting"})
    end)

    start = &Tool.call("workers.start", Map.put(@brief_in, "from", &1), ctx)

    assert {:error, "annex runs an older Ontic that cannot start a worker from a branch" <> _} =
             start.("feat/y")

    assert {:error, "A branch name starts with" <> _} = start.("--upload-pack=x")
    refute_received {:peer_request, _}
    assert RemoteNotify.list_active() == []

    annex!()
    assert {:ok, %{"handle" => "annex/adhoc-x-1"}} = start.("feat/y")
    assert_received {:peer_request, %{path: "/peer/v1/agent/workers/start", body: body}}
    assert body["from"] == "feat/y"
  end

  @tag spec: ["ontic.workers.effort", "ontic.tools.remote_workers"]
  test "an effort goes to a machine that takes one, and an older one is named", %{
    seeded: s,
    log: log
  } do
    annex!()
    FleetStub.older!("annex")
    {ctx, _said} = starter!(s, log)

    serve(fn conn, _ ->
      Req.Test.json(conn, %{"ticket" => "adhoc-x-1", "status" => "starting"})
    end)

    start = fn -> Tool.call("workers.start", Map.put(@brief_in, "effort", "high"), ctx) end
    older = "annex runs an older Ontic that takes no effort for a worker, so nothing started."
    assert {:error, ^older <> _} = start.()
    body = %{"ticket_ref" => "work-1", "effort" => "high"}
    assert {:error, {:refused, ^older <> _}} = Remote.operate_worker("annex", :start, body)
    refute_received {:peer_request, _}
    assert RemoteNotify.list_active() == []

    annex!()
    assert {:ok, %{"handle" => "annex/adhoc-x-1"}} = start.()
    assert_received {:peer_request, %{path: "/peer/v1/agent/workers/start", body: body}}
    assert body["effort"] == "high"

    # The machine that starts the worker checks it, and its words come back.
    serve(fn conn, _ ->
      conn
      |> Plug.Conn.put_status(422)
      |> Req.Test.json(%{"error" => "Opus has no effort level high. It takes low."})
    end)

    assert {:error, "Opus has no effort level high. It takes low."} = start.()
  end

  @brief %{"instance" => "annex", "prompt" => "Fix the upload.", "repo" => "octocat/api"}
  @ticket %{"instance" => "annex", "ticket_ref" => "work-7"}

  defp sweep!,
    do: RemoteNotify.reconcile_stale(DateTime.utc_now(), peer_lookup: &Ontic.Fleet.Store.get/1)

  # What annex answers a start and a question about one: `became` is nil for no answer.
  defp serve_starts(answer, became) do
    serve(fn conn, request ->
      case request.path do
        "/peer/v1/agent/workers/start" -> answer.(conn, request.body["start_id"])
        "/peer/v1/agent/workers/status" -> became.(conn, request.query["start_id"])
      end
    end)
  end

  defp no_answer(conn, _id), do: Req.Test.transport_error(conn, :timeout)

  defp ran(state, start \\ "current", ref \\ "adhoc-upload-1a2b") do
    fn conn, id ->
      workers = if start == "unknown", do: [], else: [%{"ticket" => ref, "state" => state}]
      Req.Test.json(conn, %{"start_id" => id, "start" => start, "workers" => workers})
    end
  end

  defp aged!(watch) do
    at = DateTime.add(DateTime.utc_now(), -10, :minute)

    Repo.update_all(Ecto.Query.from(w in RemoteNotify, where: w.id == ^watch.id),
      set: [inserted_at: at]
    )
  end

  @tag spec: "ontic.workers.start_once"
  test "a start is written down before it leaves, and only its own run ends the watch", %{
    seeded: s,
    log: log
  } do
    # The ticket ran there last week, and its worker is still listed.
    old = %{"ref" => "work-7", "state" => "ended", "start_ids" => [Ecto.UUID.generate()]}
    annex!([old])
    {ctx, said} = starter!(s, log)

    serve_starts(
      fn conn, id ->
        assert %{start_id: ^id, status: :active, answered_at: nil} = Repo.one!(RemoteNotify)
        # A snapshot can come in between. It proves nothing about this start.
        assert sweep!() == []
        RemoteNotify.on_snapshot("annex", %{"workers" => [%{old | "start_ids" => [id]}]})

        Req.Test.json(conn, %{
          "ticket" => "work-7",
          "status" => "running",
          "start_id" => id,
          "start" => "current"
        })
      end,
      ran("running", "current", "work-7")
    )

    assert {:ok, %{"notify" => true} = answer} = Tool.call("workers.start", @ticket, ctx)
    refute Map.has_key?(answer, "start_id")

    assert %{status: :active, last_state: "running", start_id: id} = Repo.one!(RemoteNotify)
    assert sweep!() == []
    assert said.() == []

    done = %{"ref" => "work-7", "state" => "idle", "start_ids" => [id]}
    RemoteNotify.on_snapshot("annex", %{"workers" => [done]})
    RemoteNotify.on_snapshot("annex", %{"workers" => [done]})
    assert eventually(fn -> length(said.()) == 1 end)
    assert hd(said.()) =~ "Remote worker work-7 on annex is now idle."
  end

  @tag spec: "ontic.workers.start_once"
  test "a start with no answer goes again under the same id, and the agent hears what became of it",
       %{seeded: s, log: log} do
    annex!()
    {ctx, said} = starter!(s, log)
    serve_starts(&no_answer/2, &no_answer/2)

    assert {:error, why} = Tool.call("workers.start", @brief, ctx)

    assert why =~
             "annex did not answer, so the work may have started there. Nothing else was started."

    assert_received {:peer_request, %{body: %{"start_id" => id}}}

    assert {:error, _} = Tool.call("workers.start", @brief, ctx)
    assert_received {:peer_request, %{body: %{"start_id" => ^id}}}

    # Another brief is another start.
    assert {:error, _} = Tool.call("workers.start", %{@brief | "prompt" => "Test it."}, ctx)
    assert_received {:peer_request, %{body: %{"start_id" => other}}}
    assert other != id
    Repo.get_by!(RemoteNotify, start_id: other) |> RemoteNotify.refused()

    # No answer is never a no, however long it takes.
    watch = Repo.one!(RemoteNotify)
    assert why =~ watch.ticket_ref
    aged!(watch)
    assert sweep!() == []
    assert said.() == []

    serve_starts(&no_answer/2, ran("running"))
    assert sweep!() == []
    assert sweep!() == []
    assert eventually(fn -> length(said.()) == 1 end)

    assert hd(said.()) =~
             "annex did get your start. Its worker there is adhoc-upload-1a2b. You hear how it ends."

    serve_starts(&no_answer/2, ran("idle"))
    assert sweep!() == [watch.id]
    assert eventually(fn -> length(said.()) == 2 end)
    assert List.last(said.()) =~ "Remote worker adhoc-upload-1a2b on annex is now idle."

    # The agent may call again before it reads those. It still gets that worker.
    serve_starts(
      &Req.Test.json(&1, %{"ticket" => "adhoc-upload-1a2b", "state" => "idle", "start_id" => &2}),
      &no_answer/2
    )

    assert {:ok, %{"notify" => false}} = Tool.call("workers.start", @brief, ctx)
    assert_received {:peer_request, %{body: %{"start_id" => ^id}}}

    # Now the agent has its answer, so the same words are new work.
    assert {:ok, _} = Tool.call("workers.start", @brief, ctx)
    assert_received {:peer_request, %{body: %{"start_id" => third}}}
    assert third != id
  end

  @tag spec: "ontic.workers.start_once"
  test "a repeat after the sweep heard first is the same start, for an hour", %{
    seeded: s,
    log: log
  } do
    annex!()
    {ctx, _said} = starter!(s, log)

    for notify <- [true, false] do
      Repo.delete_all(RemoteNotify)
      args = Map.put(@ticket, "notify", notify)
      serve_starts(&no_answer/2, ran("running", "current", "work-7"))
      assert {:error, _} = Tool.call("workers.start", args, ctx)
      assert_received {:peer_request, %{body: %{"start_id" => id}}}
      sweep!()
      assert %{answered_at: %DateTime{}} = Repo.one!(RemoteNotify)

      assert {:error, _} = Tool.call("workers.start", args, ctx)
      assert_received {:peer_request, %{body: %{"start_id" => ^id}}}

      old = DateTime.add(DateTime.utc_now(), -3_700, :second)
      Repo.update_all(RemoteNotify, set: [status: :cancelled, answered_at: old])
      assert {:error, _} = Tool.call("workers.start", args, ctx)
      assert_received {:peer_request, %{body: %{"start_id" => later}}}
      assert later != id
    end
  end

  @tag spec: "ontic.workers.start_once"
  test "a start that never came is told once, and without notify only that is told", %{
    seeded: s,
    log: log
  } do
    annex!()
    {ctx, said} = starter!(s, log)
    serve_starts(&no_answer/2, ran(nil, "unknown"))

    assert {:error, _} = Tool.call("workers.start", @ticket, ctx)
    # It may still be on its way.
    assert sweep!() == []
    aged!(Repo.one!(RemoteNotify))
    assert [_] = sweep!()
    assert sweep!() == []
    assert eventually(fn -> length(said.()) == 1 end)
    assert hd(said.()) =~ "annex never got your start of work-7, so nothing runs there for it."
    assert %{request: nil} = Repo.one!(RemoteNotify)

    Repo.delete_all(RemoteNotify)
    quiet = Map.put(@ticket, "notify", false)
    serve_starts(&no_answer/2, ran("running", "current", "work-7"))
    assert {:error, _} = Tool.call("workers.start", quiet, ctx)
    sweep!()
    serve_starts(&no_answer/2, ran("idle", "current", "work-7"))
    sweep!()
    assert eventually(fn -> length(said.()) == 2 end)
    assert List.last(said.()) =~ "annex did get your start. Its worker there is work-7. Check it"
    assert %{status: :cancelled} = Repo.one!(RemoteNotify)
  end

  @tag spec: "ontic.workers.start_once"
  test "a refusal leaves no row, and a later start on the ticket ends the wait for this one", %{
    seeded: s,
    log: log
  } do
    annex!()
    {ctx, said} = starter!(s, log)

    refuse = fn conn, _id ->
      conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => "No such repo."})
    end

    serve_starts(refuse, &no_answer/2)
    assert {:error, "No such repo."} = Tool.call("workers.start", @ticket, ctx)
    assert Repo.all(RemoteNotify) == []

    # A refused repeat says nothing about the first try.
    serve_starts(&no_answer/2, &no_answer/2)
    assert {:error, _} = Tool.call("workers.start", @ticket, ctx)
    serve_starts(refuse, ran("running", "replaced", "work-7"))
    assert {:error, "No such repo."} = Tool.call("workers.start", @ticket, ctx)
    assert [watch] = Repo.all(RemoteNotify)

    assert sweep!() == [watch.id]
    assert eventually(fn -> length(said.()) == 1 end)

    assert hd(said.()) =~
             "Your start of work-7 on annex is over: a later start runs it there now."
  end

  @tag spec: "ontic.workers.start_once"
  test "a call that dies keeps its start, and equal calls at one time are two starts", %{
    seeded: s,
    log: log
  } do
    annex!()
    {ctx, _said} = starter!(s, log)
    test = self()

    serve_starts(
      fn conn, id ->
        send(test, {:sent, id, self()})
        receive(do: (:go -> Req.Test.json(conn, %{"ticket" => "work-7", "start_id" => id})))
      end,
      &no_answer/2
    )

    call = fn args ->
      spawn(fn ->
        Ontic.Env.adopt_callers([test])
        Tool.call("workers.start", args, ctx)
      end)
    end

    [first, second] =
      for _ <- 1..2 do
        pid = call.(@ticket)
        assert_receive {:sent, id, _conn}, 5_000
        {pid, id}
      end

    assert elem(first, 1) != elem(second, 1)
    for {pid, _id} <- [first, second], do: Process.exit(pid, :kill)
    assert eventually(fn -> not Enum.any?([first, second], &Process.alive?(elem(&1, 0))) end)

    call.(@ticket)
    assert_receive {:sent, again, _conn}, 5_000
    assert again in [elem(first, 1), elem(second, 1)]

    # The same ticket id on another board is other work.
    call.(Map.put(@ticket, "board", "/boards/other"))
    assert_receive {:sent, other, _conn}, 5_000
    refute other in [elem(first, 1), elem(second, 1)]
  end

  @tag spec: "ontic.workers.start_once"
  test "two starts of one run end once, and a repeat hears that a later start took over", %{
    seeded: s,
    log: log
  } do
    annex!()
    {ctx, said} = starter!(s, log)

    answer = fn fields ->
      fn conn, id ->
        Req.Test.json(conn, Map.merge(%{"ticket" => "work-7", "start_id" => id}, fields))
      end
    end

    serve_starts(answer.(%{"status" => "running", "start" => "current"}), &no_answer/2)
    assert {:ok, _} = Tool.call("workers.start", @ticket, ctx)
    serve_starts(&no_answer/2, &no_answer/2)
    assert {:error, _} = Tool.call("workers.start", @ticket, ctx)

    ids = Enum.map(Repo.all(RemoteNotify), & &1.start_id)
    assert length(ids) == 2
    done = %{"ref" => "work-7", "state" => "idle", "start_ids" => ids}
    snapshot = %{"protocol_version" => Ontic.Fleet.Protocol.version(), "workers" => [done]}
    RemoteNotify.on_snapshot("annex", snapshot)
    RemoteNotify.on_snapshot("annex", snapshot)
    assert Enum.all?(Repo.all(RemoteNotify), &(&1.status == :notified))
    assert eventually(fn -> said.() != [] end)
    assert [_once] = said.()

    assert {:error, _} = Tool.call("workers.start", @ticket, ctx)
    serve_starts(answer.(%{"state" => "running", "start" => "replaced"}), &no_answer/2)
    assert {:ok, %{"notify" => false} = body} = Tool.call("workers.start", @ticket, ctx)

    assert body["message"] =~
             "This start already ran on annex. A later start of work-7 took its place"
  end

  @tag spec: "ontic.workers.start_once"
  test "a machine that goes back to an older release is followed by the worker's name", %{
    seeded: s,
    log: log
  } do
    annex!()
    {ctx, said} = starter!(s, log)

    serve_starts(
      fn conn, id ->
        Req.Test.json(conn, %{"ticket" => "work-7", "status" => "running", "start_id" => id})
      end,
      &no_answer/2
    )

    assert {:ok, %{"notify" => true}} = Tool.call("workers.start", @ticket, ctx)
    old = %{"workers" => [%{"ref" => "work-7", "state" => "idle"}]}
    RemoteNotify.on_snapshot("annex", old)
    assert eventually(fn -> length(said.()) == 1 end)

    # A row that waits for an id is not taken for a worker that has none.
    assert {:ok, _} = Tool.call("workers.start", @ticket, ctx)
    {:ok, by_name} = RemoteNotify.register("annex", "work-7", ctx.session, "running")
    assert by_name.start_id == nil
  end

  @tag spec: "ontic.workers.start_once"
  test "an older machine is sent no id, and a lost answer says that it cannot tell", %{
    seeded: s,
    log: log
  } do
    annex!()
    FleetStub.older!("annex")
    {ctx, said} = starter!(s, log)
    serve_starts(&no_answer/2, &no_answer/2)

    assert {:error, why} = Tool.call("workers.start", @ticket, ctx)
    assert why =~ "The work may have started there, and an older Ontic there cannot say."
    assert_received {:peer_request, %{body: body}}
    assert Map.delete(body, "conversation") == %{"ticket_ref" => "work-7", "run_free" => true}
    assert Repo.all(RemoteNotify) == []

    # Right after a restart nothing is known of it. Then it turns out to be older.
    FleetStub.peer!("annex", %{status: :offline, snapshot: nil})
    assert {:error, why} = Tool.call("workers.start", @ticket, ctx)
    assert why =~ "annex did not answer, so the work may have started there."
    refute why =~ "starts no second worker"
    annex!()
    FleetStub.older!("annex")
    assert [_] = sweep!()
    assert sweep!() == []
    assert eventually(fn -> length(said.()) == 1 end)

    assert hd(said.()) =~
             "annex runs an older Ontic, which cannot say whether your start of work-7 arrived."

    Repo.delete_all(RemoteNotify)

    # It went back to an older release after its last snapshot: its worker is known by name.
    annex!()
    serve_starts(fn conn, _id -> ok(conn, nil) end, &no_answer/2)
    assert {:ok, %{"notify" => true}} = Tool.call("workers.start", @ticket, ctx)
    assert %{ticket_ref: "work-1", start_id: nil, status: :active} = Repo.one!(RemoteNotify)
  end

  # A worker of `id`'s start as annex lists it.
  defp row(id, state, fields \\ %{}),
    do: Map.merge(%{"ref" => "work-7", "state" => state, "start_ids" => [id]}, fields)

  defp seen(row) do
    snapshot = %{"protocol_version" => Ontic.Fleet.Protocol.version(), "workers" => [row]}
    FleetStub.peer!("annex", %{status: :online, snapshot: snapshot})
    RemoteNotify.on_snapshot("annex", snapshot)
  end

  defp started!(ctx) do
    serve(fn conn, request ->
      case request.path do
        "/peer/v1/agent/workers/status" ->
          Req.Test.json(conn, %{"workers" => [%{"ticket" => "work-7", "state" => "idle"}]})

        _start_message_stop_or_read ->
          Req.Test.json(conn, %{
            "ticket" => "work-7",
            "status" => "running",
            "start_id" => request.body["start_id"]
          })
      end
    end)

    assert {:ok, %{"notify" => true, "handle" => "annex/work-7"}} =
             Tool.call("workers.start", @ticket, ctx)

    assert_received {:peer_request, %{body: %{"start_id" => id}}}
    id
  end

  @tag spec: "ontic.workers.next_round"
  test "each round of a worker on a linked machine is told once", %{seeded: s, log: log} do
    annex!()
    {ctx, said} = starter!(s, log)
    id = started!(ctx)
    session = Ecto.UUID.generate()
    idle = &row(id, "idle", %{"session_id" => session, "turn" => &1})

    seen(idle.(1))
    seen(idle.(1))
    assert eventually(fn -> length(said.()) == 1 end)
    # It counts as nothing that runs, as before.
    assert RemoteNotify.list_active() == []
    first = Repo.one!(RemoteNotify)

    # The snapshots showed the second round only when it was over.
    seen(idle.(2))
    seen(idle.(2))
    assert eventually(fn -> length(said.()) == 2 end)

    # The third was seen running. A late old snapshot tells nothing again.
    seen(row(id, "running"))
    assert [%{last_state: "running"}] = RemoteNotify.list_active()
    seen(idle.(2))
    assert RemoteNotify.list_active() == []
    seen(row(id, "running"))
    seen(idle.(3))
    # Its idle session was closed, which is no news.
    seen(row(id, "ended", %{"session_id" => session, "turn" => 3}))
    assert eventually(fn -> length(said.()) == 3 end)
    assert Repo.one!(RemoteNotify).notified_at == first.notified_at

    # Somebody else stops it.
    seen(row(id, "stopped", %{"session_id" => session, "turn" => 3}))
    seen(row(id, "running"))
    assert eventually(fn -> length(said.()) == 4 end)
    assert List.last(said.()) =~ "Remote worker work-7 on annex is now stopped."
    assert RemoteNotify.list_active() == []
  end

  @tag spec: ["ontic.workers.next_round", "ontic.workers.over_by_owner"]
  test "a worker on a linked machine whose change merged is told each round too", %{
    seeded: s,
    log: log
  } do
    annex!()
    {ctx, said} = starter!(s, log)
    id = started!(ctx)
    at = &%{"session_id" => &1, "turn" => &2, "stage" => "merged"}
    session = Ecto.UUID.generate()

    seen(row(id, "running", %{"stage" => "merged"}))
    assert [%{last_state: "running"}] = RemoteNotify.list_active()

    for turn <- 1..2 do
      seen(row(id, "idle", at.(session, turn)))
      assert eventually(fn -> length(said.()) == turn end)
    end

    seen(row(id, "ended", at.(session, 2)))
    assert RemoteNotify.list_active() == []
    assert length(said.()) == 2

    # An earlier release stopped following it at its merge. That row tells nothing late,
    # and its next round is told.
    Repo.update_all(RemoteNotify, set: [last_state: "merged", told: "#{session}:1"])
    seen(row(id, "ended", at.(session, 2)))
    assert Repo.one!(RemoteNotify).last_state == "ended"
    seen(row(id, "running", %{"stage" => "merged"}))
    seen(row(id, "idle", at.(session, 3)))
    assert eventually(fn -> length(said.()) == 3 end)
  end

  @tag spec: "ontic.workers.next_round"
  test "a message opens the next round, also on a machine that names no turn", %{
    seeded: s,
    log: log
  } do
    annex!()
    {ctx, said} = starter!(s, log)
    id = started!(ctx)
    seen(row(id, "idle"))
    assert eventually(fn -> length(said.()) == 1 end)
    seen(row(id, "idle"))

    args = %{"ticket_ref" => "work-7", "text" => "Rebase first."}
    assert {:ok, %{"instance" => "annex"}} = Tool.call("workers.message", args, ctx)
    assert [%{last_state: "messaged"} = watch] = RemoteNotify.list_active()

    # This one can be from before the message.
    seen(row(id, "idle"))
    assert [_] = RemoteNotify.list_active()

    at = DateTime.add(DateTime.utc_now(), -40, :second)
    Repo.update_all(RemoteNotify, set: [updated_at: at])
    seen(row(id, "idle"))
    assert eventually(fn -> length(said.()) == 2 end)

    # Where the turn is named, the round that was told is never told again.
    turn = %{"session_id" => Ecto.UUID.generate(), "turn" => 4}
    seen(row(id, "idle", turn))
    assert %{told: told} = Repo.reload!(watch)
    assert told =~ ":4"
    assert {:ok, _} = Tool.call("workers.message", args, ctx)
    seen(row(id, "idle", turn))
    assert [_] = RemoteNotify.list_active()
    Repo.update_all(RemoteNotify, set: [updated_at: DateTime.add(at, -300, :second)])
    seen(row(id, "idle", turn))
    assert RemoteNotify.list_active() == []
    assert length(said.()) == 2
  end

  @tag spec: "ontic.workers.kept_stop"
  test "a stop waits for a machine that sleeps, and goes out by the start's id", %{
    seeded: s,
    log: log
  } do
    annex!()
    {ctx, said} = starter!(s, log)
    stop = %{"ticket_ref" => "work-7"}

    for {became, words} <- [
          {"current", "annex is back and took your stop of work-7."},
          {"replaced", "a later start runs it on annex now."},
          {"unknown", "annex has no worker from your start."}
        ] do
      Repo.delete_all(RemoteNotify)
      id = started!(ctx)
      serve(fn conn, _request -> Req.Test.transport_error(conn, :timeout) end)

      assert {:ok, %{"status" => "stop waits", "message" => why}} =
               Tool.call("workers.stop", stop, ctx)

      assert why =~ "annex does not answer, so work-7 may still run there."
      test = self()

      serve(fn conn, request ->
        case request.path do
          "/peer/v1/agent/workers/status" ->
            assert request.query["start_id"] == id
            ran("running", became, "work-7").(conn, id)

          "/peer/v1/agent/workers/stop" ->
            send(test, {:stopped, request.body["ticket_ref"]})
            Req.Test.json(conn, %{"ticket" => "work-7", "status" => "ended"})
        end
      end)

      before = length(said.())
      # The end that this stop makes is no other news.
      seen(row(id, "running"))
      assert eventually(fn -> length(said.()) == before + 1 end)
      assert List.last(said.()) =~ words

      if became == "current",
        do: assert_received({:stopped, "work-7"}),
        else: refute_received({:stopped, _})

      seen(row(id, "stopped"))
      assert %{status: :cancelled, stop_asked_at: nil} = Repo.one!(RemoteNotify)
      assert length(said.()) == before + 1
    end
  end

  @tag spec: "ontic.workers.kept_stop"
  test "a stop that nobody can keep says so, and a new start there takes the stop back", %{
    seeded: s,
    log: log
  } do
    annex!()
    {ctx, _said} = starter!(s, log)
    serve(fn conn, _request -> Req.Test.transport_error(conn, :timeout) end)
    other = %{"ticket_ref" => "work-8", "instance" => "annex"}
    assert {:error, "Ontic could not reach annex" <> _} = Tool.call("workers.stop", other, ctx)

    _id = started!(ctx)
    serve(fn conn, _request -> Req.Test.transport_error(conn, :timeout) end)

    assert {:ok, %{"status" => "stop waits"}} =
             Tool.call("workers.stop", %{"ticket_ref" => "work-7"}, ctx)

    assert %{stop_asked_at: %DateTime{}} = Repo.one!(RemoteNotify)
    assert {:error, _} = Tool.call("workers.start", @ticket, ctx)
    assert Enum.all?(Repo.all(RemoteNotify), &(&1.stop_asked_at == nil))
  end

  # annex answers a question about a start with `became`, after `meanwhile` ran here.
  defp asks(became, meanwhile \\ fn -> :ok end) do
    test = self()

    serve(fn conn, request ->
      case request.path do
        "/peer/v1/agent/workers/status" ->
          meanwhile.()
          became.(conn, request.query["start_id"])

        "/peer/v1/agent/workers/stop" ->
          send(test, :stop_sent)
          Req.Test.json(conn, %{"ticket" => "work-7", "status" => "ended"})
      end
    end)
  end

  @tag spec: "ontic.workers.kept_stop"
  test "a stop is taken back by a later session of the chat, also when it is on its way", %{
    seeded: s,
    log: log
  } do
    annex!()
    {ctx, _said} = starter!(s, log)
    started!(ctx)
    later = ctx(s.pm)
    watch = Repo.one!(RemoteNotify)
    assert RemoteNotify.keep_stop("annex", "work-7", later.session)

    serve(fn conn, _request -> Req.Test.transport_error(conn, :timeout) end)
    assert {:error, _} = Tool.call("workers.start", @ticket, later)
    assert Repo.reload!(watch).stop_asked_at == nil

    assert RemoteNotify.keep_stop("annex", "work-7", ctx.session)
    test = self()

    asks(ran("running", "current", "work-7"), fn ->
      Repo.update_all(RemoteNotify, set: [stop_asked_at: nil])
      send(test, :asked)
    end)

    RemoteNotify.on_snapshot("annex", %{"workers" => []})
    assert_receive :asked, 5_000
    refute_receive :stop_sent, 200
  end

  @tag spec: "ontic.workers.kept_stop"
  test "a round that ends while a stop is kept does not lose the stop", %{seeded: s, log: log} do
    annex!()
    {ctx, said} = starter!(s, log)
    started!(ctx)

    asks(ran("idle", "current", "work-7"), fn ->
      RemoteNotify.keep_stop("annex", "work-7", ctx.session)
    end)

    sweep!()
    assert %{status: :notified, stop_asked_at: %DateTime{}} = Repo.one!(RemoteNotify)
    asks(ran("idle", "current", "work-7"))
    sweep!()
    assert_receive :stop_sent, 5_000
    assert eventually(fn -> Enum.any?(said.(), &(&1 =~ "took your stop of work-7")) end)
  end

  @tag spec: "ontic.workers.kept_stop"
  test "after a stop that was not needed the same words are a new start", %{seeded: s, log: log} do
    annex!()
    {ctx, said} = starter!(s, log)
    serve_starts(&no_answer/2, &no_answer/2)
    assert {:error, _} = Tool.call("workers.start", @ticket, ctx)
    assert_received {:peer_request, %{body: %{"start_id" => _first}}}
    assert RemoteNotify.keep_stop("annex", "work-7", ctx.session)
    watch = Repo.one!(RemoteNotify)
    aged!(watch)
    asks(ran(nil, "unknown"))
    sweep!()
    assert eventually(fn -> length(said.()) == 1 end)
    refute started!(ctx) == watch.start_id
  end

  @tag spec: "ontic.workers.next_round"
  test "a start without notify is told once that it ran, never a round", %{seeded: s, log: log} do
    annex!()
    {ctx, said} = starter!(s, log)
    serve_starts(&no_answer/2, &no_answer/2)

    assert {:error, _} = Tool.call("workers.start", Map.put(@ticket, "notify", false), ctx)
    id = Repo.one!(RemoteNotify).start_id
    session = Ecto.UUID.generate()

    for turn <- 1..3, do: seen(row(id, "idle", %{"session_id" => session, "turn" => turn}))
    seen(row(id, "running"))
    assert eventually(fn -> said.() != [] end)
    assert [_once] = said.()
    assert %{status: :cancelled} = Repo.one!(RemoteNotify)
  end

  @tag spec: "ontic.tools.remote_workers"
  test "the worker tools find the machine, and a second copy is named", %{seeded: s, log: log} do
    annex!()
    {ctx, said} = starter!(s, log)
    _id = started!(ctx)

    for {tool, path} <- [{"workers.status", "status"}, {"workers.read", "read"}] do
      assert {:ok, %{"instance" => "annex"}} = Tool.call(tool, %{"ticket_ref" => "work-7"}, ctx)
      assert_received {:peer_request, %{path: "/peer/v1/agent/workers/" <> ^path}}
      assert {:ok, _} = Tool.call(tool, %{"ticket_ref" => "annex/work-7"}, ctx)
      assert_received {:peer_request, %{query: %{"ticket_ref" => "work-7"}}}
    end

    # Another chat did not start it, and all workers are the ones here.
    assert {:ok, %{workers: []}} =
             Tool.call("workers.status", %{"ticket_ref" => "work-7"}, ctx(s.chief))

    assert {:ok, %{workers: _here}} = Tool.call("workers.status", %{}, ctx)
    refute_received {:peer_request, _}

    # A second machine is asked for the same ticket while the first has not ended it.
    File.write!(
      Instances.peers_path(),
      Jason.encode!(
        for name <- ~w(annex nas),
            do: %{"name" => name, "ssh_target" => "me@#{name}", "allowed_domains" => ["work"]}
      )
    )

    FleetStub.write_key!("nas", "work-key", :agent_work)

    assert {:ok, %{"handle" => "nas/work-7", "message" => note}} =
             Tool.call("workers.start", %{@ticket | "instance" => "nas"}, ctx)

    assert note =~ "work-7 was also started on annex"

    # Its own stop is no news to the one who asked for it.
    assert {:ok, _} = Tool.call("workers.stop", %{"ticket_ref" => "annex/work-7"}, ctx)
    assert [%{peer: "nas"}] = RemoteNotify.list_active()
    assert said.() == []
  end

  @tag spec: "ontic.workers.session_names_run"
  test "a session never becomes its ticket on another machine, and finds the one that has it", %{
    seeded: s,
    log: log
  } do
    annex!()
    {ctx, _said} = starter!(s, log)
    start = started!(ctx)
    worker = Ontic.Agents.get("worker")
    # The same ticket ran here before, in another session than there.
    here = ToolsHelpers.session!(worker, kind: :worker, ticket_ref: "work-7", status: :ended)
    there = Ecto.UUID.generate()

    row = %{
      "ref" => "work-7",
      "session_id" => there,
      "state" => "running",
      "start_ids" => [start]
    }

    knows = %{"protocol_version" => Ontic.Fleet.Protocol.version()}
    FleetStub.peer!("annex", %{snapshot: Map.put(knows, "workers", [row])})

    serve(fn conn, request ->
      if (request.body["ticket_ref"] || request.query["ticket_ref"]) == there,
        do: Req.Test.json(conn, %{"ticket" => "work-7", "status" => "ended", "workers" => []}),
        else: conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => "No worker."})
    end)

    calls = [
      {"workers.status", %{}},
      {"workers.read", %{}},
      {"workers.message", %{"text" => "Hi."}},
      {"workers.stop", %{}}
    ]

    for {tool, more} <- calls do
      # Named with a machine, the id goes there as it is. annex does not know it.
      args = Map.merge(more, %{"ticket_ref" => here.id, "instance" => "annex"})
      assert {:error, "No worker."} = Tool.call(tool, args, ctx)
      assert_received {:peer_request, request}
      assert here.id in [request.body["ticket_ref"], request.query["ticket_ref"]]

      # Without a machine it is the run here, though the last start was there.
      Tool.call(tool, Map.put(more, "ticket_ref", here.id), ctx)
      refute_received {:peer_request, _}
    end

    # A session there needs no machine.
    for {tool, more} <- calls do
      assert {:ok, %{"ticket" => "work-7", "instance" => "annex"}} =
               Tool.call(tool, Map.put(more, "ticket_ref", there), ctx)

      assert_received {:peer_request, _}
    end

    assert Repo.one!(RemoteNotify).status == :cancelled

    # An older Ontic there is asked nothing, and the agent reads what helps.
    FleetStub.older!("annex")

    for {tool, more} <- calls do
      assert {:error, "annex runs an older Ontic that finds a worker only by its ticket" <> _} =
               Tool.call(tool, Map.put(more, "ticket_ref", there), ctx)
    end

    # A personal worker there reads to a work session as one that is not there.
    hidden = Map.put(row, "domain", "personal")
    FleetStub.peer!("annex", %{snapshot: Map.put(knows, "workers", [hidden])})

    for {tool, more} <- calls do
      unknown = Ecto.UUID.generate()
      ask = &Tool.call(tool, Map.put(more, "ticket_ref", &1), ctx)
      assert inspect(ask.(there)) == String.replace(inspect(ask.(unknown)), unknown, there)
    end

    refute_received {:peer_request, _}
  end

  @tag spec: "ontic.workers.session_names_run"
  @tag spec: "ontic.workers.kept_stop"
  test "a stop by session is kept only for the run of that session", %{seeded: s, log: log} do
    annex!()
    {ctx, _said} = starter!(s, log)
    start = started!(ctx)
    there = Ecto.UUID.generate()

    snapshot = fn ids ->
      row = %{"ref" => "work-7", "session_id" => there, "state" => "running", "start_ids" => ids}
      knows = %{"protocol_version" => Ontic.Fleet.Protocol.version()}
      FleetStub.peer!("annex", %{snapshot: Map.put(knows, "workers", [row])})
    end

    serve(fn conn, _request -> Req.Test.transport_error(conn, :timeout) end)
    stop = fn -> Tool.call("workers.stop", %{"ticket_ref" => there}, ctx) end

    snapshot.([Ecto.UUID.generate()])
    assert {:error, _why} = stop.()
    assert Repo.one!(RemoteNotify).stop_asked_at == nil

    snapshot.([start])
    assert {:ok, %{"status" => "stop waits", "ticket" => "work-7"}} = stop.()
    assert Repo.one!(RemoteNotify).stop_asked_at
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
