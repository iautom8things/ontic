defmodule Ontic.Tools.ThreadOpenTest do
  # thread.open (TG3): a project thread opened here on the fake harness,
  # or on another machine through its agent endpoint with the key the
  # target's domain needs, grouped with its caller. And conversations.read
  # on another machine. The peer answers through Req.Test.
  use Ontic.RuntimeCase, async: true

  @moduletag :tools

  alias Ontic.{FakeHarness, FleetStub, Instances, Projects, Repo, ThreadGroups, Threads, Tools}
  alias Ontic.Holds.Hold
  alias Ontic.Runtime.Inbox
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

  defp conflict(domain),
    do: fn conn, _request ->
      conn |> Plug.Conn.put_status(409) |> Req.Test.json(%{"domain" => domain})
    end

  @tag spec: "ontic.tools.thread_open"
  @tag spec: "ontic.thread_groups.auto_group"
  test "a work PM opens a thread here: it starts on the brief and joins the PM's group", %{
    seeded: s,
    log: log
  } do
    ctx = ctx(s.pm, "work")

    brief = String.duplicate("Read the retry module. ", 1000) <> "Report."
    assert {:ok, %{thread: thread, group: %{id: group_id}}} = open(ctx, args(%{"brief" => brief}))
    "thread:" <> id = thread.key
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

    assert ThreadGroups.group_of({:thread, id}) == group_id
    assert ThreadGroups.group_of({:agent, s.pm.id}) == group_id
    assert Open.open_count(%{session_id: ctx.session.id, domain: :work}) == 1
  end

  @tag spec: "ontic.tools.thread_open"
  test "the thread soft limit warns without blocking, after project and domain checks", %{
    seeded: s
  } do
    ctx = ctx(s.pm, "work")
    helper = %{ctx | session: %{ctx.session | kind: :helper}}

    assert {:error, "A helper cannot open threads." <> _} = open(helper, args())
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
  test "remote thread.open and conversations.read use caller domain keys, auto-group, and enforce cross-domain boundaries",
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

    extra = %{"instance" => "annex", "project" => "support-triage", "harness" => "codex"}
    assert {:ok, %{thread: thread, group: %{id: group_id}}} = open(work, args(extra))
    assert thread.key == "annex:thread:t-9"
    assert ThreadGroups.group_of({:peer, "annex", "thread:t-9"}) == group_id

    assert_received {:peer_request, request}

    assert {request.method, request.path, request.key} ==
             {"POST", "/peer/v1/agent/threads", ["Bearer work-key"]}

    assert %{"idempotency_key" => idem} = request.body
    assert {:ok, _} = open(work, args(extra))
    assert_received {:peer_request, %{body: %{"idempotency_key" => ^idem}}}

    # Work caller cannot open in a personal project on peer; personal caller holds on work project.
    serve(conflict("personal"))
    assert {:error, refusal} = open(work, args(%{"instance" => "annex", "project" => "garden"}))

    assert refusal ==
             "garden on annex is a personal project, which a work thread cannot open threads in."

    assert_received {:peer_request, %{key: ["Bearer work-key"]}}

    mine = ctx(s.pm, "personal")
    serve(conflict("work"))

    assert {:ok, %{delivery: "waiting for Owner", hold: ref}} =
             open(mine, args(%{"instance" => "annex", "project" => "support-triage"}))

    assert_received {:peer_request, %{key: ["Bearer personal-key"]}}
    assert %Hold{kind: :cross_domain} = Repo.get_by!(Hold, ref: ref)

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

  defp shared_caller do
    %{project: project, agent: agent} = env_pm!()
    {:ok, _} = Projects.update(:owner, project, %{allow_work_profiles: true})
    {:ok, _} = Ontic.Agents.update(:owner, agent, %{tools: ["thread.open"]}, agent.version)
    ctx(agent, "work")
  end

  @tag spec: "ontic.tools.thread_open"
  test "a shared project's work brief opens directly without per-call digest walls" do
    caller = shared_caller()
    assert {:ok, %{thread: _}} = open(caller, args())
    assert Repo.aggregate(Hold, :count) == 0
  end
end
