defmodule Ontic.Tools.ThreadOpenTest do
  # thread.open (TG3): a project thread opened here on the fake harness,
  # or on another machine through its agent endpoint with the key the
  # target's domain needs, grouped with its caller. And conversations.read
  # on another machine. The peer answers through Req.Test.
  use Ontic.RuntimeCase, async: true

  @moduletag :tools

  alias Ontic.{
    FakeHarness,
    FleetStub,
    Instances,
    Projects,
    Repo,
    Runtime,
    ThreadGroups,
    Threads,
    Tools
  }

  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.ThreadGroups.Open

  setup do
    FleetStub.use_stub!()
    put_env(Ontic.Instances.Config, name: "homebox")
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)
    :ok
  end

  defp ctx(agent, profile),
    do: agent |> Ontic.ToolsHelpers.session!(%{profile: profile}) |> Ontic.ToolsHelpers.ctx()

  defp open(ctx, args), do: Tools.call(ctx, "thread.open", args)

  defp args(extra \\ %{}),
    do:
      Map.merge(
        %{"title" => "Check retries", "brief" => "Read the retry module.", "project" => "triage"},
        extra
      )

  defp peers!(domains) do
    File.mkdir_p!(Path.dirname(Instances.peers_path()))

    File.write!(
      Instances.peers_path(),
      Jason.encode!([
        %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => domains}
      ])
    )

    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp serve(answer) do
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      request = %{
        method: conn.method,
        path: conn.request_path,
        key: Plug.Conn.get_req_header(conn, "authorization"),
        body: if(body == "", do: %{}, else: Jason.decode!(body))
      }

      send(test, {:peer_request, request})
      answer.(conn, request)
    end)
  end

  @tag spec: "ontic.tools.threads_there"
  test "a thread opened there is put away and renamed there, beside those here", %{seeded: s} do
    peers!(["work"])
    work = ctx(s.pm, "work")
    {:ok, here} = Threads.create(s.triage, %{title: "Here"}, by: :owner)
    [one, two] = for _ <- 1..2, do: Ecto.UUID.generate()

    serve(fn conn, %{body: body} ->
      done =
        for "thread:" <> id = key <- Enum.map(body["threads"], &("thread:" <> &1)),
            id != two,
            do: %{"thread" => id, "key" => key, "title" => "There"}

      left =
        for ^two <- body["threads"], do: %{"thread" => two, "why" => "Left alone. It is working."}

      Req.Test.json(conn, %{"done" => done, "left_alone" => left})
    end)

    assert {:ok, %{"key" => key, "title" => "There"}} =
             Tools.call(work, "thread.rename", %{"thread" => "annex/" <> one, "title" => "There"})

    assert key == "annex:thread:" <> one

    assert_received {:peer_request,
                     %{method: "POST", path: "/peer/v1/agent/threads/change"} = ask}

    assert ask.key == ["Bearer work-key"]

    assert %{"action" => "thread.rename", "threads" => [^one], "title" => "There"} = ask.body
    assert ask.body["opener"] == Threads.Starter.key(work.session.id)

    assert {:error, "Left alone. It is working."} =
             Tools.call(work, "thread.settle", %{"thread" => "annex:thread:" <> two})

    assert_received {:peer_request, _settle}

    # One call for a machine, and each thread has its outcome.
    keys = [here.id, "annex/" <> one, "annex/" <> two, "homebox/" <> here.id]
    assert {:ok, answer} = Tools.call(work, "thread.settle", %{"threads" => keys})
    assert_received {:peer_request, %{body: %{"threads" => [_one, _two]}}}
    refute_received {:peer_request, _more}
    assert [%{thread: mine}, %{"thread" => theirs}] = answer.settled
    assert {mine, theirs} == {here.id, "annex/" <> one}

    assert [%{"thread" => "annex/" <> ^two, "why" => "Left alone. It is working."}] =
             answer.left_alone

    # An older Ontic there says so, and the thread here is settled all the same.
    serve(fn conn, _request -> Plug.Conn.send_resp(conn, 404, "") end)
    assert {:ok, answer} = Tools.call(work, "thread.unsettle", %{"threads" => keys})
    assert [%{thread: ^mine}] = answer.unsettled
    assert [%{why: "annex runs an Ontic" <> _}, %{why: _}] = answer.left_alone

    # A name with a slash that is no linked machine is no thread here either.
    assert {:error, "No thread in your project has that id."} =
             Tools.call(work, "thread.archive", %{"thread" => "nowhere/" <> one})
  end

  @tag spec: "ontic.agents.host"
  test "a thread with no machine named opens on the Host of the project's PM", %{seeded: s} do
    peers!(["work"])
    work = ctx(s.pm, "work")
    lead = Ontic.Agents.get(s.triage.lead_agent_id)
    {:ok, _} = Ontic.Agents.update(:owner, lead, %{default_instance: "annex"}, lead.version)

    entry = %{
      "slug" => "triage-there",
      "name" => s.triage.name,
      "domain" => "work",
      "no_repo" => true,
      "repo" => nil,
      "lead" => nil
    }

    # It has the project under another name for the address.
    leads = fn rows ->
      FleetStub.peer!("annex", %{status: :online, snapshot: %{"leads" => rows}})
    end

    id = Ecto.UUID.generate()

    opened = %{
      "thread_id" => id,
      "session_id" => "s-1",
      "key" => "thread:" <> id,
      "title" => "Check retries",
      "project" => "triage"
    }

    leads.([Map.put(entry, "slug", s.triage.slug)])
    serve(fn conn, _request -> Req.Test.json(conn, opened) end)
    assert {:ok, %{message: message, thread: %{instance: "annex"}}} = open(work, args())
    assert message =~ "annex is the Host saved for its PM."

    assert_received {:peer_request,
                     %{path: "/peer/v1/agent/threads", body: %{"project" => "triage"}}}

    # A machine named by hand wins, this one too.
    assert {:ok, %{thread: %{instance: nil}}} = open(work, args(%{"instance" => "homebox"}))
    refute_received {:peer_request, _}

    # A refusal opens it here and says so.
    serve(fn conn, _request ->
      conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{"error" => "No room there."})
    end)

    assert {:ok, %{message: message, thread: %{instance: nil}}} =
             open(work, args(%{"title" => "Two"}))

    assert message =~ "Started on this machine."
    assert message =~ "No room there."

    # With no answer it may run there, so none opens here.
    before = Repo.aggregate(Threads.Thread, :count)
    serve(fn conn, _request -> Req.Test.transport_error(conn, :timeout) end)
    assert {:error, why} = open(work, args(%{"title" => "Three"}))
    assert why =~ "may have opened on annex"
    assert Repo.aggregate(Threads.Thread, :count) == before

    leads.([])
    assert {:ok, %{message: message}} = open(work, args(%{"title" => "Four"}))
    assert message =~ "annex does not have"
  end

  defp conflict(domain),
    do: fn conn, _request ->
      conn |> Plug.Conn.put_status(409) |> Req.Test.json(%{"domain" => domain})
    end

  @tag spec: "ontic.tools.thread_open"
  @tag spec: "ontic.thread_groups.auto_group"
  test "a work PM opens a thread here: it starts on the brief and in no group", %{
    seeded: s,
    log: log
  } do
    ctx = ctx(s.pm, "work")

    brief = String.duplicate("Read the retry module. ", 1000) <> "Report."
    assert {:ok, %{thread: thread, group: nil}} = open(ctx, args(%{"brief" => brief}))
    "thread:" <> id = thread.key
    assert thread.to == id
    assert %{title: "Check retries", project_id: project_id} = Threads.get(id)
    assert project_id == s.triage.id
    assert thread.session

    assert eventually(fn ->
             Enum.any?(
               FakeHarness.prompts(log),
               &String.ends_with?(
                 &1["text"],
                 "[Ontic: Triage PM, session #{ctx.session.id}, sent this with thread.open. Not from Owner.]\n\n#{brief}"
               )
             )
           end)

    assert ThreadGroups.index().groups == []
    assert Open.open_count(%{session_id: ctx.session.id, domain: :work}) == 1
  end

  @tag spec: "ontic.tools.thread_open"
  test "a helper opens a thread", %{seeded: s} do
    pm = ctx(s.pm, "work").session

    helper =
      Ontic.ToolsHelpers.session!(Ontic.Agents.get("helper"), %{
        kind: :helper,
        parent_session_id: pm.id,
        project_id: s.triage.id,
        profile: "work",
        domain: :work
      })

    assert {:ok, %{thread: %{project: "triage"}}} = open(Ontic.ToolsHelpers.ctx(helper), args())
  end

  @tag spec: "ontic.tools.thread_open"
  test "the thread soft limit warns without blocking, after project and domain checks", %{
    seeded: s
  } do
    ctx = ctx(s.pm, "work")

    assert {:error, missing} = open(ctx, Map.delete(args(), "project"))
    assert missing =~ "helpers.ask"

    u = System.unique_integer([:positive])

    {:ok, home} =
      Projects.create(:owner, %{name: "Home #{u}", slug: "home-#{u}", domain: :personal})

    assert {:error, refusal} = open(ctx, args(%{"project" => home.slug}))
    assert refusal =~ "personal project"
    assert Repo.aggregate(Hold, :count) == 0

    for n <- 1..Open.cap() do
      live = Ontic.ToolsHelpers.session!(s.pm)

      {:ok, _row} =
        Inbox.put(live.id, %{
          message_id: "open-#{n}",
          by: :peer,
          text: "Brief #{n}",
          from: %{session_id: ctx.session.id, via: Open.via()}
        })
    end

    assert {:ok, %{thread: _}} = open(ctx, args())
    assert Repo.aggregate(Hold, :count) == 0
  end

  @tag spec: "ontic.tools.thread_open"
  @tag spec: "ontic.tools.remote_conversations"
  test "remote thread.open and conversations.read use caller domain keys, join a named group, and enforce cross-domain boundaries",
       %{seeded: s} do
    peers!(["work", "personal"])
    work = ctx(s.pm, "work")

    serve(fn conn, _request ->
      Req.Test.json(conn, %{
        "thread_id" => "t-9",
        "session_id" => "s-9",
        "key" => "thread:t-9",
        "title" => "Check retries",
        "project" => "support-triage",
        "harness" => "codex",
        "model" => "gpt-5"
      })
    end)

    extra = %{
      "instance" => "annex",
      "project" => "support-triage",
      "harness" => "codex",
      "group" => "Retries"
    }

    assert {:ok, %{thread: thread, group: %{id: group_id}}} = open(work, args(extra))
    assert thread.key == "annex:thread:t-9"
    assert thread.to == "annex/t-9"
    assert ThreadGroups.group_of({:peer, "annex", "thread:t-9"}) == group_id

    assert_received {:peer_request, request}

    assert {request.method, request.path, request.key} ==
             {"POST", "/peer/v1/agent/threads", ["Bearer work-key"]}

    assert %{"idempotency_key" => idem, "opener" => opener} = request.body
    assert opener == "chat:" <> s.pm.id
    assert {:ok, _} = open(work, args(extra))
    assert_received {:peer_request, %{body: %{"idempotency_key" => ^idem}}}

    # Another program or model for the same brief is another request.
    for {pick, value} <- [{"harness", "claude"}, {"model", "gpt-5"}, {"profile", "second"}] do
      assert {:ok, _} = open(work, args(Map.put(extra, pick, value)))
      assert_received {:peer_request, %{body: %{"idempotency_key" => other} = body}}
      assert body[pick] == value
      refute other == idem
    end

    # A project of the other domain on the peer is a caution, either way.
    serve(conflict("personal"))
    assert {:error, refusal} = open(work, args(%{"instance" => "annex", "project" => "garden"}))

    assert refusal =~ "garden on annex is a personal project, so this crosses"

    assert_received {:peer_request, %{key: ["Bearer work-key"]}}

    mine = ctx(s.pm, "personal")
    serve(conflict("work"))

    assert {:error, "support-triage on annex is a work project" <> _} =
             open(mine, args(%{"instance" => "annex", "project" => "support-triage"}))

    assert_received {:peer_request, %{key: ["Bearer personal-key"]}}
    refute_received {:peer_request, _}
    refute Repo.exists?(Hold)

    # Remote conversations.read enforces peer domain keys.
    peers!(["work"])

    serve(fn conn, _request ->
      Req.Test.json(conn, %{"session" => "s-9", "harness" => "codex", "messages" => []})
    end)

    assert {:ok, %{"session" => "s-9", "instance" => "annex"}} =
             Tools.call(work, "conversations.read", %{"session" => "s-9", "instance" => "annex"})

    assert_received {:peer_request,
                     %{path: "/peer/v1/agent/sessions/s-9", key: ["Bearer work-key"]}}

    peers!(["personal"])

    assert {:error, "annex holds only personal sessions" <> _} =
             Tools.call(work, "conversations.read", %{"session" => "s-9", "instance" => "annex"})

    refute_received {:peer_request, _}
  end

  # A thread on a project whose PM asks, and the project a brief can name.
  defp opener!(permission) do
    %{project: project, agent: pm} = env_pm!()
    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: pm.id})
    {:ok, _} = Ontic.Agents.update(:owner, pm, %{tools: ["thread.open"]}, pm.version)
    {:ok, thread} = Threads.create(project, %{permission: permission}, by: :owner)

    ctx =
      pm
      |> Ontic.ToolsHelpers.session!(%{thread_id: thread.id, mode: permission})
      |> Ontic.ToolsHelpers.ctx()

    {ctx, args(%{"project" => project.slug})}
  end

  defp opened!(ctx, args) do
    assert {:ok, %{thread: %{key: "thread:" <> id, session: session_id}}} = open(ctx, args)
    {id, session_id}
  end

  defp modes(id, session_id),
    do: {Threads.get(id).permission, Repo.get!(Session, session_id).mode}

  # Recovery's launch, after the session's process died with the app.
  defp restart!(session_id) do
    kill!(Runtime.whereis(session_id))
    assert eventually(fn -> is_nil(Runtime.whereis(session_id)) end)
    row = Repo.get!(Session, session_id)

    {:ok, id} = Runtime.start_session(row.agent_id, resume: row, thread_id: row.thread_id)
    id
  end

  # The owner ends the session, and their next message starts another.
  defp new_session!(session_id) do
    row = Repo.get!(Session, session_id)
    {pid, ref} = monitor!(session_id)
    _ = Runtime.end_session(session_id)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}, 10_000
    {:ok, id} = Runtime.start_session(row.agent_id, thread_id: row.thread_id)
    refute id == session_id
    id
  end

  @tag spec: "ontic.tools.thread_open"
  test "a Run free thread opens Run free threads, through a restart and a new session" do
    {ctx, args} = opener!(:run_free)

    {id, session_id} = opened!(ctx, args)
    assert modes(id, session_id) == {:run_free, :run_free}

    session_id = restart!(session_id)
    assert modes(id, session_id) == {:run_free, :run_free}

    session_id = new_session!(session_id)
    assert modes(id, session_id) == {:run_free, :run_free}
  end

  @tag spec: "ontic.tools.thread_open"
  test "the owner's later Ask me on an opened thread stays through a restart and a new session" do
    {ctx, args} = opener!(:run_free)
    {id, session_id} = opened!(ctx, args)

    {:ok, _} = Threads.update(Threads.get(id), %{permission: :ask}, by: :owner)
    {:ok, :ask} = Runtime.Session.set_permission(session_id, :ask)

    session_id = restart!(session_id)
    assert modes(id, session_id) == {:ask, :ask}

    session_id = new_session!(session_id)
    assert modes(id, session_id) == {:ask, :ask}
  end

  @tag spec: "ontic.tools.thread_open"
  test "an Ask me thread opens on the PM's default, and no argument picks Run free" do
    {ctx, args} = opener!(:ask)
    {id, session_id} = opened!(ctx, Map.put(args, "permission", "run_free"))
    assert modes(id, session_id) == {:ask, :ask}
  end

  @tag spec: "ontic.tools.thread_open"
  test "a Run free worker and a caller on another machine open on the PM's default" do
    {ctx, args} = opener!(:run_free)
    worker = %{ctx.session | kind: :worker}

    for from <- [
          %{session_id: worker.id, session: worker, domain: :personal},
          %{session_id: Ecto.UUID.generate(), instance: "annex", domain: :personal}
        ] do
      assert {:ok, opened} = Open.open(from, args)
      assert modes(opened.thread_id, opened.session_id) == {:ask, :ask}
    end
  end

  @tag spec: ["ontic.tools.thread_open", "ontic.workers.keeps_ask"]
  test "an Ask me thread opens one that asks on a PM that runs free, here and there" do
    {ctx, args} = opener!(:ask)
    pm = Ontic.Agents.get(ctx.agent.id)
    {:ok, _} = Ontic.Agents.update(:owner, pm, %{permission: :run_free}, pm.version)
    {id, _session_id} = opened!(ctx, args)
    assert Threads.get(id).permission == :run_free

    # The word of a linked machine counts whatever the switch here says.
    from = %{session_id: Ecto.UUID.generate(), instance: "annex", domain: :personal, ask?: true}
    assert {:ok, opened} = Open.open(from, args)
    assert modes(opened.thread_id, opened.session_id) == {:ask, :ask}

    :ok = Ontic.Safety.Switches.switch(:owner, :ask_first, false)
    {id, session_id} = opened!(ctx, Map.put(args, "title", "Check again"))
    assert modes(id, session_id) == {:ask, :ask}

    peers!(["personal"])
    there = Map.merge(args, %{"instance" => "annex", "project" => "garden"})
    answer = %{"key" => "thread:t-1", "thread_id" => "t-1", "session_id" => "s-1"}
    answer = Map.merge(answer, %{"title" => "Check retries", "project" => "garden"})
    serve(fn conn, _request -> Req.Test.json(conn, answer) end)
    assert {:error, "You ask first" <> _} = open(ctx, there)
    refute_received {:peer_request, _request}

    FleetStub.peer!("annex", %{snapshot: %{"protocol_version" => 27}})
    assert {:ok, _} = open(ctx, there)
    assert_received {:peer_request, %{body: %{"ask" => true}}}
  end

  defp shared_caller do
    %{agent: agent} = env_pm!()
    {:ok, _} = Ontic.Agents.update(:owner, agent, %{tools: ["thread.open"]}, agent.version)
    ctx(agent, "work")
  end

  @tag spec: "ontic.tools.thread_open"
  @tag spec: "ontic.domains.req.crossing_caution"
  test "a thread on a work login opens threads in its own personal project, and in another after a yes" do
    caller = shared_caller()
    own = Repo.get!(Projects.Project, caller.session.project_id)
    assert own.domain == :personal
    {:ok, _} = Projects.update(:owner, own, %{lead_agent_id: caller.agent.id})
    assert Ontic.Tools.Context.work?(caller)
    u = System.unique_integer([:positive])

    {:ok, other} =
      Projects.create(:owner, %{name: "Other #{u}", slug: "other-#{u}", domain: :personal})

    {:ok, _} = Projects.update(:owner, other, %{lead_agent_id: caller.agent.id})
    assert {:ok, %{thread: _}} = open(caller, args(%{"project" => own.slug}))
    crossing = args(%{"project" => other.slug})
    agreed = Map.put(crossing, "owner_agreed", true)

    say = fn by, n ->
      Inbox.put(caller.session.id, %{
        message_id: "say-#{n}",
        by: by,
        text: "Yes.",
        from: %{session_id: caller.session.id, via: "messages.send"}
      })
    end

    # Not before the caution, not on its own word, and not on another agent's.
    {:ok, _} = say.(:owner, 1)
    assert {:error, caution} = open(caller, agreed)
    assert caution =~ "Other #{u} is a personal project" or caution =~ "is a personal project"
    assert caution =~ "Nothing started. Ask Owner in this chat."
    {:ok, _} = say.(:peer, 2)
    assert {:error, _} = open(caller, agreed)

    {:ok, _} = say.(:owner, 3)
    assert {:error, _} = open(caller, crossing)
    assert {:ok, %{thread: %{project: _}}} = open(caller, agreed)

    # The yes counts for the thread, also in its next session.
    next = Ontic.ToolsHelpers.session!(caller.agent, %{profile: "work", domain: :work})
    assert {:ok, _} = open(Ontic.ToolsHelpers.ctx(next), crossing)
    assert Repo.aggregate(Hold, :count) == 0
  end

  @tag spec: "ontic.tools.thread_open"
  test "a shared project's work brief opens directly without per-call digest walls" do
    caller = shared_caller()
    assert {:ok, %{thread: _}} = open(caller, args())
    assert Repo.aggregate(Hold, :count) == 0
  end
end
