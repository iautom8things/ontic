Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.Peer.SharedProjectTest do
  # What a machine with a link for work reads and does in the one personal project that the
  # owner opened to it, and what stays closed there. ClosedProjectTest asks about the others.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.shared_project"

  import Ecto.Query, only: [from: 2]
  import Ontic.RuntimeCase, only: [await_event: 2, await_status: 2]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{
    Agents,
    FakeHarness,
    FleetStreamAdapter,
    FleetStub,
    Holds,
    Projects,
    Repo,
    Runtime,
    Threads
  }

  alias Ontic.Swarms.{Member, Post, Swarm}
  alias Ontic.Worktrees.Diff
  alias OnticWeb.AgentRouter

  alias OnticWeb.Peer.{
    ChildController,
    OperatorController,
    RowController,
    Scope,
    ThreadFilesController,
    ThreadTabsController
  }

  alias OnticWeb.ThreadLive.Remote

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    FleetStub.use_stub!(heartbeat_ms: 50)
    FleetStub.write_key!("annex", "operator-key")
    allow!(["work"])
    opened = project!("Larkspur")
    {:ok, opened} = Projects.update_autonomy(:owner, opened, %{"linked_messages" => true})
    closed = project!("Quillfeather")
    pm = agent!("larkspur-pm", opened)
    {:ok, opened: opened, closed: closed, pm: pm, clerk: agent!("quillfeather-pm", closed)}
  end

  defp allow!(domains, entry \\ %{}) do
    path = Ontic.Instances.peers_path()
    entry = Map.merge(entry, %{name: "annex", ssh_target: "me@annex", allowed_domains: domains})
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp project!(name) do
    {:ok, project} =
      Projects.create(:owner, %{name: name, slug: String.downcase(name), domain: :personal})

    project
  end

  defp agent!(slug, project) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug,
        name: slug <> " agent",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    agent
  end

  defp thread!(project, agent, title) do
    {:ok, thread} = Threads.create(project, %{title: title}, by: :owner)
    thread |> Ecto.Changeset.change(agent_id: agent.id) |> Repo.update!()
  end

  defp call(method, path, params \\ %{}) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer operator-key")
    |> dispatch(OnticWeb.AgentEndpoint, method, path, params)
  end

  defp start!(agent) do
    {:ok, id} = Runtime.start_session(agent, [])
    Phoenix.PubSub.subscribe(Ontic.PubSub, Runtime.topic(id))
    await_event(id, {:session_started, _})
    id
  end

  defp thread_path(slug, rest \\ ""), do: "/peer/v1/operator/threads/#{slug}#{rest}"

  # The stream's chunks reach the test as {:fleet_stream, 1, chunk}.
  defp stream!(slug) do
    test = self()

    Task.async(fn ->
      build_conn(:get, thread_path(slug, "/stream"))
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header("authorization", "Bearer operator-key")
      |> FleetStreamAdapter.wrap(test, 1)
      |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
    end)
  end

  # What the stream sent until `words` came.
  defp sent_until(words, sent \\ "") do
    if sent =~ words do
      sent
    else
      receive do
        {:fleet_stream, 1, chunk} -> sent_until(words, sent <> chunk)
      after
        5_000 -> flunk("no #{words} in #{sent}")
      end
    end
  end

  defp ends?(stream), do: Task.yield(stream, 3_000) || (FleetStreamAdapter.stop(stream) && nil)

  test "a page of many messages asks about each agent that wrote them once", c do
    opened = session!(c.pm, %{thread_id: thread!(c.opened, c.pm, "A plan").id})
    closed = session!(c.clerk, %{thread_id: thread!(c.closed, c.clerk, "Another plan").id})

    page = fn count ->
      for n <- 1..count, session <- [opened, closed] do
        sender = %{"by" => "peer", "name" => "Agent of the project", "session_id" => session.id}
        %{"id" => "sent-#{n}", "type" => "sent", "text" => "Hello", "sender" => sender}
      end
    end

    # The first read of the test also pays for what is kept after it.
    Remote.with_facts(page.(1), :work)
    {_shown, few} = queries(fn -> Remote.with_facts(page.(1), :work) end)
    {{shown, _facts}, many} = queries(fn -> Remote.with_facts(page.(100), :work) end)

    assert length(shown) == 200

    assert Enum.uniq(Enum.map(shown, &Map.take(&1["sender"], ["name", "session_id"]))) == [
             %{"name" => "Agent of the project", "session_id" => nil},
             %{"name" => "Another agent", "session_id" => nil}
           ]

    assert few > 0 and many == few
  end

  defp queries(fun) do
    test = self()
    id = {__MODULE__, make_ref()}
    count = fn _, _, _, _ -> if self() == test, do: send(test, id) end
    :telemetry.attach(id, [:ontic, :repo, :query], count, nil)
    result = fun.()
    :telemetry.detach(id)
    {result, received(id, 0)}
  end

  defp received(id, count) do
    receive do
      ^id -> received(id, count + 1)
    after
      0 -> count
    end
  end

  test "a new route about a thread needs a line that says who gets it of a shared project" do
    for %{path: path, plug: plug, plug_opts: action} <- Phoenix.Router.routes(AgentRouter),
        Scope.rule(plug, action) == :thread,
        do:
          assert(
            Scope.shares(plug, action) in [:messages, :files, :full, :closed],
            "#{path} needs a line in @shares of OnticWeb.Peer.Scope"
          )
  end

  test "each route that names a thread, and which of them an opened one passes", c do
    thread = thread!(c.opened, c.pm, "A plan")
    other = thread!(c.closed, c.clerk, "Another plan")

    messages =
      ~w(thread thread_stream thread_send thread_file thread_cancel thread_stop thread_act)a ++
        ~w(thread_hold thread_holds thread_hold_about)a

    messages =
      for(action <- messages, do: {OperatorController, action}) ++
        for action <- ~w(shown shown_content)a, do: {ThreadFilesController, action}

    files =
      for(action <- ~w(diff diff_file)a, do: {ThreadFilesController, action}) ++
        for action <- ~w(council council_answer)a, do: {ThreadTabsController, action}

    assert passed([thread.id, c.pm.slug], [other.id, c.clerk.slug], :messages) ==
             Enum.sort(messages)

    assert passed([thread.id, c.pm.slug], [other.id, c.clerk.slug], :files) ==
             Enum.sort(messages ++ files)

    steps =
      for action <-
            ~w(thread_activity thread_call thread_work thread_lineage thread_info thread_usage thread_turn)a,
          do: {OperatorController, action}

    tabs =
      for action <- ~w(ledger fact compaction swarm swarm_found swarm_lines preview)a,
          do: {ThreadTabsController, action}

    made =
      for action <- ~w(marks artifacts artifact artifact_image)a,
          do: {ThreadFilesController, action}

    steps = made ++ tabs ++ steps

    acts =
      for action <- ~w(thread_permission thread_switch thread_end)a,
          do: {OperatorController, action}

    children = for action <- [:create, :show], do: {ChildController, action}

    assert passed([thread.id, c.pm.slug], [other.id, c.clerk.slug], :full) ==
             Enum.sort(messages ++ files ++ steps ++ children ++ [{RowController, :act} | acts])
  end

  defp passed(open, closed, shares) do
    passed =
      for %{verb: verb, path: "/peer/v1" <> _ = path, plug: plug, plug_opts: action} <-
            Phoenix.Router.routes(AgentRouter),
          Scope.rule(plug, action) == :thread,
          slug <- open ++ closed,
          passes?(verb, path, slug, %{"act" => "read"}, shares) do
        assert slug in open, "#{path} passes a closed thread"
        {plug, action}
      end

    passed |> Enum.uniq() |> Enum.sort()
  end

  # The plug alone, so nothing that passes runs.
  defp passes?(verb, path, slug, parts, shares) do
    path =
      Regex.replace(~r/:(\w+)/, path, fn _all, part ->
        Map.get(Map.put(parts, "slug", slug), part, "x-1")
      end)

    conn =
      build_conn(verb, path)
      |> Plug.Conn.assign(:peer_name, "annex")
      |> Plug.Conn.assign(:peer_domains, [:work])
      |> Plug.Conn.assign(:peer_shares, shares)
      |> Plug.Conn.put_private(:phoenix_router, AgentRouter)

    %{path_params: params} = Phoenix.Router.route_info(AgentRouter, conn.method, path, "")
    not Scope.call(%{conn | params: params}, []).halted
  end

  @tag leak: 11
  test "an act is opened by its name", c do
    thread = thread!(c.opened, c.pm, "A plan")

    acts = ~w(read send_now take_back find unread inspector retry_list retry decide remember
              undo_saved side_ask side_close fresh refresh_models place place_pick projects
              attach_project rename suggest_name restore_name settle unsettle snooze wake archive
              unarchive chat_settle chat_snooze started stop_started start_preview look_preview
              stop_preview swarm_post swarm_stop swarm_delete something_new)

    path = thread_path(":slug", "/act/:act")

    open = fn level ->
      Enum.filter(acts, &passes?(:post, path, thread.id, %{"act" => &1}, level))
    end

    assert open.(:messages) == ~w(read send_now take_back find)
    assert open.(:files) == open.(:messages)

    # Nothing moves it to a project or a folder.
    assert acts -- open.(:full) == ~w(place place_pick projects attach_project something_new)

    refused = call(:post, thread_path(thread.id, "/act/projects"))
    assert %{"error" => "Do that on " <> _} = json_response(refused, 403)
  end

  @tag leak: 10
  test "below full the calls, the tabs, the artifacts and the settings of a thread stay here",
       c do
    thread = thread!(c.opened, c.pm, "A plan")

    for {verb, rest} <- [
          get: "/activity",
          get: "/calls/c-1",
          get: "/work/w-1",
          get: "/ledger",
          get: "/context",
          get: "/artifacts",
          get: "/diff",
          get: "/conversation",
          post: "/permission",
          post: "/switch",
          post: "/lead",
          post: "/end"
        ],
        do: assert(call(verb, thread_path(thread.id, rest)).status == 403, rest)

    session = session!(c.pm, %{thread_id: thread.id})
    assert call(:get, "/peer/v1/sessions/#{session.id}").status == 404
  end

  describe "a link that also sees changed files and council rooms" do
    setup c do
      allow!(["work"], %{shared_projects: "files"})
      folder = "shared" |> Ontic.TestTmp.physical_dir!() |> Ontic.TestTmp.board!(beadwork: false)
      patch = "diff --git a/x b/x\n--- a/x\n+++ b/x\n@@ -0,0 +1 @@\n+Water the beds"
      answer = %{uncommitted: [%{path: "plan.md"}], patches: %{"plan.md" => patch}}
      Ontic.TestEnv.put(Diff, impl: Diff.Stub, answers: %{folder => answer})
      {:ok, opened} = Projects.update(:owner, c.opened, %{workdir: folder})
      thread = opened |> thread!(c.pm, "A plan") |> bind!(folder)
      {:ok, folder: folder, opened: opened, thread: thread}
    end

    defp bind!(thread, folder) do
      thread
      |> Ecto.Changeset.change(worktree: folder, worktree_state: :ready)
      |> Repo.update!()
    end

    defp seat!(c, thread, attrs) do
      parent = session!(c.pm, %{thread_id: thread.id, project_id: thread.project_id})

      seat = %{
        kind: :helper,
        parent_session_id: parent.id,
        project_id: thread.project_id,
        domain: parent.domain,
        council_id: Ecto.UUID.generate(),
        council_topic: "where the beds go",
        council_position: 1
      }

      session!(Agents.get("helper"), Map.merge(seat, attrs))
    end

    test "reads the diff of a shared thread, of its own folder and no other", c do
      page = call(:get, thread_path(c.thread.id)) |> json_response(200)
      assert page["thread"]["takes"] == ~w(files diff turn_diff councils)

      listing = call(:get, thread_path(c.thread.id, "/diff")) |> json_response(200)
      assert [%{"path" => "plan.md"}] = listing["files"]
      file = thread_path(c.thread.id, "/diff/file")
      assert call(:get, file, %{"path" => "plan.md"}).resp_body =~ "Water the beds"

      # The folder is of a project that nobody opened too, and then of none.
      {:ok, _} = Projects.update(:owner, c.closed, %{workdir: c.folder})
      assert call(:get, thread_path(c.thread.id, "/diff")).status == 422
      page = call(:get, thread_path(c.thread.id)) |> json_response(200)
      refute "diff" in page["thread"]["takes"]

      strange =
        "strange" |> Ontic.TestTmp.physical_dir!() |> Ontic.TestTmp.board!(beadwork: false)

      thread = c.opened |> thread!(c.pm, "Elsewhere") |> bind!(strange)
      assert call(:get, thread_path(thread.id, "/diff")).status == 422
    end

    test "opens no thread that is not shared, and none that moved from there", c do
      other = c.closed |> thread!(c.clerk, "Another plan") |> bind!(c.folder)
      moved = thread!(c.closed, c.clerk, "It came later")
      session!(c.clerk, %{thread_id: moved.id, project_id: c.closed.id, status: :ended})
      {:ok, moved} = Threads.attach_project(moved, c.opened)
      bind!(moved, c.folder)

      for id <- [other.id, moved.id],
          rest <- ["", "/diff", "/councils/x-1"],
          do: assert(call(:get, thread_path(id, rest)).status == 403, rest)

      for rest <- ~w(/activity /calls/c-1 /ledger /artifacts /info),
          do: assert(call(:get, thread_path(c.thread.id, rest)).status == 403, rest)
    end

    test "reads how the members of a council stand, and nothing they do", c do
      # The name of a login crosses only when it is marked for the link's domain.
      {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "secret-login"}, :personal)
      seat = seat!(c, c.thread, %{council_outcome: :running, profile: "secret-login"})
      path = "/councils/#{seat.council_id}"
      answer = call(:get, thread_path(c.thread.id, path))
      assert %{"topic" => "where the beds go", "panes" => panes} = json_response(answer, 200)

      assert [%{"outcome" => "running", "profile" => nil, "opens" => false}] =
               json_response(answer, 200)["members"]

      for {_id, pane} <- panes, do: assert(pane["steps"] == [])
      refute answer.resp_body =~ "secret-login"

      allow!(["work"])
      assert call(:get, thread_path(c.thread.id, path)).status == 403
    end

    @tag leak: 6
    test "an open stream ends when the link gets less", c do
      stream = stream!(c.pm.slug)
      sent_until("event: page")
      allow!(["work"])
      Phoenix.PubSub.broadcast(Ontic.PubSub, Agents.Presence.topic(), {:thread_changed, :lead})
      assert {:ok, %{status: 200}} = ends?(stream)
    end

    test "gets the councils and the changed files of a turn, each by its name", c do
      alias OnticWeb.ThreadLive.{Remote, RemoteDiff}
      edited = %{files: ["shared/plan.md"], count: 1, adds: 1, dels: 0}

      entries = [
        %{
          "id" => "r-1",
          "type" => "run",
          "label" => "Read",
          "edited" => edited,
          "edited_paths" => ["#{c.folder}/plan.md"],
          "command" => "ls"
        },
        %{
          "id" => "council-1",
          "type" => "council",
          "topic" => "Beds",
          "secret" => 1,
          "members" => [%{"id" => "s-1", "presence" => :waiting, "secret" => 1}]
        }
      ]

      assert [%{"edited" => nil}, _council] = RemoteDiff.within(entries, nil)
      page = %{"entries" => RemoteDiff.within(entries, c.folder), "live" => nil}
      told = Remote.opened_json("entries", page, [], :files)
      assert [run, %{"topic" => "Beds", "members" => [member]}] = told["entries"]
      assert run["edited"] == %{files: ["plan.md"], count: 1, adds: 1, dels: 0}
      refute is_map_key(run, "command")
      assert member == %{"id" => "s-1", "presence" => :working, "opens" => false}
      refute inspect(told) =~ "secret"

      assert [run] = Remote.opened_json("entries", page)["entries"]
      refute is_map_key(run, "edited")
    end
  end

  describe "a link with the whole page of a thread" do
    setup c do
      allow!(["work"], %{shared_projects: "full"})
      thread = thread!(c.opened, c.pm, "A plan")
      asker = session!(c.pm, %{thread_id: thread.id, project_id: c.opened.id})
      {:ok, thread: thread, asker: asker}
    end

    defp worker!(c, ref, project, title) do
      Ontic.WorkersHelpers.insert_worker!(%{
        ticket_ref: ref,
        title: title,
        repo: "/tmp/x",
        project_id: project.id,
        domain: :personal,
        status: :started,
        started_by_session_id: c.asker.id,
        stopped_at: DateTime.utc_now()
      })
    end

    defp helper!(c, title, project) do
      session!(Agents.get("helper"), %{
        kind: :helper,
        parent_session_id: c.asker.id,
        project_id: project.id,
        title: title,
        domain: :personal,
        status: :ended,
        ended_at: DateTime.utc_now()
      })
    end

    test "Lineage lists and counts what is of opened projects alone", c do
      worker!(c, "beds-1", c.opened, "Digs the beds")
      worker!(c, "quill-1", c.closed, "Quillfeather job")
      helper!(c, "Measures the wall", c.opened)
      helper!(c, "Quillfeather helper", c.closed)

      for {project, agent, title} <- [
            {c.opened, c.pm, "Paint"},
            {c.closed, c.clerk, "Quillfeather child"}
          ] do
        project
        |> thread!(agent, title)
        |> Ecto.Changeset.change(parent_thread_id: c.thread.id, settled_at: DateTime.utc_now())
        |> Repo.update!()
      end

      answer = call(:get, thread_path(c.thread.id, "/lineage"))
      assert %{"completed" => over, "total" => 3} = json_response(answer, 200)

      assert over |> Enum.map(& &1["name"]) |> Enum.sort() ==
               ["Digs the beds", "Measures the wall", "Paint"]

      refute answer.resp_body =~ "uill"
    end

    @tag spec: "ontic.web.threads.req.stop_what_it_started"
    test "names what it started and still runs, none of it of a closed project", c do
      live = &Ecto.Changeset.change(&1, status: :running, ended_at: nil)

      for {title, project} <- [{"Measures", c.opened}, {"Quillfeather helper", c.closed}],
          do: c |> helper!(title, project) |> live.() |> Repo.update!()

      started = fn -> call(:post, thread_path(c.thread.id, "/act/started")) end
      assert %{"started" => [_measures]} = json_response(started.(), 200)
      refute started.().resp_body =~ "uill"

      allow!(["work"], %{shared_projects: "files"})
      assert started.().status == 403
    end

    @tag spec: "ontic.web.threads.req.linked_swarm_board"
    test "reads and writes the board of its swarm, and a member of a closed project by handle alone",
         c do
      swarm = Repo.insert!(%Swarm{goal: "A better hedge", domain: :personal})
      lead = %{handle: "lead", role: :coordinator, target_type: :thread, target_id: c.thread.id}
      Repo.insert!(struct(Member, Map.put(lead, :swarm_id, swarm.id)))

      for {handle, project, n} <- [{"digger", c.opened, 1}, {"quill", c.closed, 2}] do
        worker = worker!(c, handle <> "-1", project, "Work of " <> handle)

        member =
          Repo.insert!(%Member{
            swarm_id: swarm.id,
            handle: handle,
            role: :author,
            target_type: :worker,
            target_id: worker.ticket_ref
          })

        post = %{swarm_id: swarm.id, n: n, by: :member, member_id: member.id}
        Repo.insert!(struct(Post, Map.put(post, :text, "Said by " <> handle)))
      end

      board = thread_path(c.thread.id, "/swarms/#{swarm.id}")
      told = json_response(call(:get, board), 200)
      assert [%{"text" => "Said by digger"}] = told["posts"]
      members = Map.new(told["members"], &{&1["handle"], &1})
      assert members["digger"]["title"] == "Work of digger"
      assert members["quill"] |> Map.keys() |> Enum.sort() == ~w(handle presence)
      assert call(:get, board <> "/found").status == 200

      turn = json_response(call(:get, thread_path(c.thread.id, "/activity")), 200)
      assert turn["swarm"]["id"] == swarm.id

      post = fn to ->
        body = %{
          "id" => swarm.id,
          "text" => "Go on",
          "to" => to,
          "message_id" => Ecto.UUID.generate()
        }

        call(:post, thread_path(c.thread.id, "/act/swarm_post"), body)
      end

      assert post.(["quill"]).status == 422
      assert post.([]).status == 200
      assert Repo.exists?(from p in Post, where: p.swarm_id == ^swarm.id and p.by == :owner)

      other = thread!(c.closed, c.clerk, "Another plan")
      assert call(:get, thread_path(other.id, "/swarms/#{swarm.id}")).status == 403
      allow!(["work"], %{shared_projects: "files"})
      assert call(:get, board).status == 403
    end

    @tag spec: "ontic.web.shell.req.linked_pull_requests"
    test "watches a pull request for it, of a repository of an opened project alone", c do
      for {project, name} <- [{c.opened, "beds"}, {c.closed, "quill"}] do
        {:ok, _change} =
          Ontic.Ledger.transact(:owner, "Name its repository", fn _change ->
            Repo.update(Ecto.Changeset.change(project, repo_key: "github.com/garden/" <> name))
          end)
      end

      watches = fn part -> "/peer/v1/operator/pr_watches" <> part end

      start = fn thread, name ->
        target = %{"target_kind" => "thread", "target_ref" => thread.id}
        body = Map.merge(target, %{"repo" => "garden/" <> name, "number" => 7})
        call(:post, watches.("/watch"), body)
      end

      form = json_response(call(:get, watches.("/form"), %{"repo" => "garden/beds"}), 200)
      assert c.thread.id in Enum.map(form["targets"], & &1["ref"])
      refute Jason.encode!(form) =~ "uill"

      assert %{"watch_id" => id} = json_response(start.(c.thread, "beds"), 200)
      assert start.(c.thread, "quill").status == 403
      other = thread!(c.closed, c.clerk, "Another plan")
      assert start.(other, "beds").status == 403

      seen = fn ->
        rows =
          json_response(call(:get, "/peer/v1/snapshot", %{"shared" => "1"}), 200)["pr_watches"]

        said = json_response(call(:get, watches.("")), 200)["pull_requests"]
        {Enum.map(rows, & &1["id"]), Enum.map(said, & &1["id"])}
      end

      assert seen.() == {[id], [id]}
      wake = %{"watch_id" => id, "wake_on" => Ontic.PrWatcher.Watch.default_wake_on()}
      assert call(:post, watches.("/wake_on"), wake).status == 200

      allow!(["work"], %{shared_projects: "files"})
      assert seen.() == {[], []}
      assert call(:post, watches.("/stop"), %{"watch_id" => id}).status == 403
      assert start.(c.thread, "beds").status == 403

      allow!(["work"], %{shared_projects: "full"})
      assert call(:post, watches.("/stop"), %{"watch_id" => id}).status == 200
    end

    test "Lineage asks about all helpers and flows at once, however many they are", c do
      flow! = fn n ->
        Repo.insert!(%Ontic.Flows.Run{
          title: "Flow #{n}",
          project_id: c.opened.id,
          domain: :personal,
          mode: :parallel,
          status: :completed,
          parent_session_id: c.asker.id,
          parent_thread_id: c.thread.id,
          finished_at: DateTime.utc_now()
        })
      end

      add = fn range -> for n <- range, do: {helper!(c, "Helper #{n}", c.opened), flow!.(n)} end
      total = fn -> call(:get, thread_path(c.thread.id, "/lineage")) |> json_response(200) end
      add.(1..2)
      assert total.()["total"] == 4
      {_answer, few} = queries(total)
      add.(3..12)
      {answer, many} = queries(total)
      # Lineage reads in this process here, so the numbers hold its queries.
      assert few > 30
      assert {answer["total"], many} == {24, few}
    end

    test "Lineage names the thread that opened this one, never one of a closed project", c do
      parent = fn thread ->
        call(:get, thread_path(thread.id, "/lineage")) |> json_response(200) |> Map.get("parent")
      end

      child = fn from ->
        c.opened
        |> thread!(c.pm, "Child")
        |> Ecto.Changeset.change(parent_thread_id: from.id, opener: "thread:" <> from.id)
        |> Repo.update!()
      end

      assert %{"name" => "A plan"} = parent.(child.(c.thread))
      assert parent.(child.(thread!(c.closed, c.clerk, "Quillfeather plan"))) == nil
    end

    test "Session info says what the thread runs on, and no ticket yet", c do
      info = call(:get, thread_path(c.thread.id, "/info")) |> json_response(200)
      assert %{"tickets" => [], "pulls" => [], "about" => %{"harness" => "claude"}} = info
    end

    test "has the cards of its threads in their places, and none about a closed project", c do
      row = waiting!(c.pm, c.thread, c.opened)
      card = decision!(row)
      closed = decision!(%{row | project_id: c.closed.id}, %{topic: "Quillfeather plan"})

      page = fn -> call(:get, thread_path(c.thread.id)) end
      held = &for(%{"type" => "held"} = entry <- json_response(&1, 200)["entries"], do: entry)
      assert [%{"item" => %{"id" => id, "shared" => true}}] = held.(page.())
      assert id =~ card.ref
      refute page.().resp_body =~ "Quillfeather"

      one = &call(:get, thread_path(c.thread.id, "/holds/#{&1.ref}"))
      assert %{"entry" => %{"item" => %{"id" => ^id}}} = json_response(one.(card), 200)
      assert one.(closed).status == 410

      # What was answered comes as a list too, by the rule of the single card.
      done = for topic <- ["First", "Second"], do: row |> decision!(%{topic: topic}) |> decided!()

      hidden =
        %{row | project_id: c.closed.id} |> decision!(%{topic: "Quillfeather"}) |> decided!()

      listed = fn ->
        json = call(:get, thread_path(c.thread.id, "/holds")) |> json_response(200)
        refute inspect(json) =~ "Quillfeather"
        assert json["next"] == nil
        for %{"item" => %{"id" => id}} <- json["entries"], do: id
      end

      newest_first = for hold <- Enum.reverse(done), do: "decision-" <> hold.ref
      assert listed.() == newest_first
      assert one.(hidden).status == 410

      # Less than all of a thread has a decision card alone, by its ref.
      tool = tool!(row)
      assert one.(tool).status == 200
      allow!(["work"], %{shared_projects: "files"})
      assert held.(page.()) == []
      assert one.(card).status == 200
      assert listed.() == newest_first
      assert one.(tool).status == 410
      assert one.(closed).status == 410
    end

    test "reads a session of an opened project, which goes on from here alone", c do
      assert call(:get, "/peer/v1/sessions/h-7").status == 404
      read = &call(:get, "/peer/v1/sessions/#{&1.id}")
      assert %{"way" => nil, "agent" => "larkspur-pm agent"} = json_response(read.(c.asker), 200)
      go_on = "/peer/v1/operator/sessions/#{c.asker.id}/continue"
      assert call(:post, go_on).status == 404

      closed = thread!(c.closed, c.clerk, "Another plan")
      closed = session!(c.clerk, %{thread_id: closed.id, project_id: c.closed.id})
      assert read.(closed).status == 404

      allow!(["work"], %{shared_projects: "files"})
      assert read.(c.asker).status == 404
    end

    test "New thread there offers the project and starts one on a login of the link", c do
      {:ok, _} = Projects.update(:owner, c.opened, %{lead_agent_id: c.pm.id})
      {:ok, _} = Projects.update(:owner, c.closed, %{lead_agent_id: c.clerk.id})
      path = "/peer/v1/operator/threads"
      names = &for(%{"project" => name} <- json_response(&1, 200)["choices"], do: name)
      offered = names.(call(:get, path, %{"domains" => "work", "shared" => "1"}))
      assert "larkspur" in offered
      refute "quillfeather" in offered
      refute "larkspur" in names.(call(:get, path, %{"domains" => "work"}))

      start = &call(:post, path, %{"project" => &1, "domains" => "personal"})
      assert %{"slug" => id} = json_response(start.("larkspur"), 200)
      assert %{project_id: project, profile: "work"} = Threads.get(id)
      assert project == c.opened.id
      assert call(:get, thread_path(id)).status == 200
      assert start.("quillfeather").status == 403

      told = &(call(:get, "/peer/v1/snapshot", %{"shared" => "1"}) |> json_response(200) |> &1.())
      assert told.(& &1["capabilities"]["shared_starts"])

      allow!(["work"], %{shared_projects: "files"})
      assert start.("larkspur").status == 403
      refute told.(& &1["capabilities"]["shared_starts"])
    end

    @tag spec: "ontic.web.threads.req.linked_new_thread"
    test "sends in a new thread, which runs on a login of the link and is seen there", c do
      {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "garden"}, :personal)
      own = c.thread |> Ecto.Changeset.change(profile: "garden") |> Repo.update!()
      offer = &json_response(call(:get, thread_path(&1.id)), 200)["thread"]["new_thread"]
      assert offer.(own) == "folder"

      send = fn thread, mid ->
        body = %{"text" => "Count the beds.", "message_id" => mid}
        call(:post, thread_path(thread.id, "/children"), body)
      end

      assert %{"slug" => id} = json_response(send.(own, "m-1"), 200)
      assert %{"slug" => ^id} = json_response(send.(own, "m-1"), 200)
      assert %{parent_thread_id: parent, harness: :claude, profile: "work"} = Threads.get(id)
      assert {parent, Threads.get(id).project_id} == {own.id, c.opened.id}
      assert call(:get, thread_path(own.id, "/children/m-1")).status == 200
      assert offer.(Threads.get(id)) == "folder"

      assert send.(thread!(c.closed, c.clerk, "Beds of others"), "m-2").status == 403

      allow!(["work"], %{shared_projects: "files"})
      assert offer.(own) == nil
      assert send.(own, "m-3").status in [403, 404]
      assert Ontic.Threads.Child.of("m-3") == nil
    end

    test "names, shelves, pins and ends a thread, and moves it nowhere", c do
      act = &call(:post, thread_path(c.thread.id, "/act/#{&1}"), &2)
      page = call(:get, thread_path(c.thread.id)) |> json_response(200)
      assert %{"whole" => true, "permission" => "run_free", "record" => record} = page["thread"]
      refute Map.has_key?(record, "folder") or Map.has_key?(record, "project_id")

      renamed = json_response(act.("rename", %{"title" => "Beds"}), 200)["record"]
      assert %{"title" => "Beds", "title_source" => _, "description" => nil} = renamed
      refute Map.has_key?(renamed, "folder") or Map.has_key?(renamed, "project_id")

      for {name, field} <- [settle: "settled_at", archive: "archived_at"] do
        assert json_response(act.(name, %{}), 200)["record"][field]
        refute json_response(act.("un#{name}", %{}), 200)["record"][field]
      end

      assert call(:post, "/peer/v1/operator/rows/#{c.thread.id}/pin").status == 200
      assert Threads.get(c.thread.id).pinned_at

      assert %{"outcome" => "idle"} =
               json_response(call(:post, thread_path(c.thread.id, "/end")), 200)

      assert %{"sessions" => 1} = json_response(act.("whole_usage", %{}), 200)

      for name <- ~w(projects attach_project place),
          do: assert(act.(name, %{}).status == 403, name)

      closed = thread!(c.closed, c.clerk, "Another plan")

      assert call(:post, thread_path(closed.id, "/act/rename"), %{"title" => "Beds"}).status ==
               403

      allow!(["work"], %{shared_projects: "files"})
      assert act.("rename", %{"title" => "Beds"}).status == 403
      assert call(:post, "/peer/v1/operator/rows/#{c.thread.id}/pin").status == 403
    end

    test "sets how free the agent is, and switches to logins of the link alone", c do
      {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "alder"}, :personal)
      ask = call(:post, thread_path(c.thread.id, "/permission"), %{"permission" => "ask"})
      assert %{"permission" => "ask"} = json_response(ask, 200)
      assert Threads.get(c.thread.id).permission == :ask

      switch =
        &call(:post, thread_path(c.thread.id, "/switch"), %{"pick" => "claude:#{&1}:sonnet"})

      assert json_response(switch.("alder"), 422)["error"] =~ "This link is for Work only"
      assert %{"outcome" => "switched"} = json_response(switch.("work"), 200)
      assert %{profile: "work", model: "sonnet"} = Threads.get(c.thread.id)

      # What the owner picked here on a login of the other domain is not named there.
      {:ok, _} = Threads.update(Threads.get(c.thread.id), %{profile: "alder"}, by: :owner)
      page = call(:get, thread_path(c.thread.id))
      assert %{"profile" => nil, "switch" => %{}} = json_response(page, 200)["thread"]
      refute page.resp_body =~ "alder"
    end

    test "runs a turn that ended early again, on a login of the link", c do
      {:ok, _} = Ontic.Domains.set_profile_domain(:owner, {:claude, "alder"}, :personal)

      c.asker
      |> Ecto.Changeset.change(status: :ended, end_reason: :crashed, ended_at: DateTime.utc_now())
      |> Repo.update!()

      page = call(:get, thread_path(c.thread.id)) |> json_response(200)
      assert %{"reason" => "crashed", "retryable" => true} = page["ended"]
      act = &call(:post, thread_path(c.thread.id, "/act/#{&1}"), &2)
      answer = act.("retry_list", %{})
      assert is_list(json_response(answer, 200)["allowed"])
      refute answer.resp_body =~ "alder"
      assert act.("retry", %{"pair" => "claude:alder"}).status == 422
    end

    defp guard!(c, name, project, attrs \\ %{}) do
      at = DateTime.add(DateTime.utc_now(), if(project == c.closed, do: 60, else: 600))

      watch =
        Repo.insert!(%Ontic.Watches.Watch{
          project_id: project && project.id,
          domain: :personal,
          kind: :interval,
          status: :active,
          target_type: :thread,
          target_id: c.thread.id,
          interval_seconds: 300,
          next_run_at: at,
          dedupe_key: name,
          label: name <> " watch"
        })

      promise =
        Repo.insert!(
          struct!(
            %Ontic.Workers.Promise{
              thread_id: c.thread.id,
              agent_id: c.pm.id,
              project_id: project && project.id,
              domain: :personal,
              summary: name <> " promise",
              status: :blocked
            },
            attrs
          )
        )

      schedule =
        Repo.insert!(%Ontic.Schedules.Schedule{
          agent_id: c.pm.id,
          thread_id: c.thread.id,
          project_id: project && project.id,
          domain: :personal,
          name: name <> " routine",
          prompt: "Look",
          cron: "0 9 * * *",
          next_run_at: at
        })

      %{watch: watch, promise: promise, schedule: schedule}
    end

    defp pr!(c, repo, number) do
      Repo.insert!(%Ontic.PrWatcher.Watch{
        repo_slug: repo,
        pr_number: number,
        domain: :personal,
        target_kind: :thread,
        target_ref: c.thread.id,
        status: :active,
        expires_at: DateTime.add(DateTime.utc_now(), 1, :day)
      })
    end

    test "reads the Ledger, with no row and no count of a closed project", c do
      {:ok, closed} =
        Projects.update(:owner, c.closed, %{repo_key: "github.com/acme/quillfeather"})

      row = waiting!(c.pm, c.thread, c.opened)
      card = decision!(row)
      tool!(row)
      decision!(%{row | project_id: closed.id}, %{topic: "Quillfeather plan"})
      beds = guard!(c, "Beds", c.opened)
      own = guard!(c, "Own", nil)
      shut = guard!(c, "Quillfeather", closed)
      pr = pr!(c, "acme/larkspur", 1)
      shut_pr = pr!(c, "Acme/Quillfeather", 2)

      # A promise of the opened project that a thread of the closed one made.
      other = thread!(closed, c.clerk, "Another plan")

      guard!(c, "Quillfeather loose", c.opened, %{thread_id: other.id}).watch
      |> Ecto.Changeset.change(status: :cancelled)
      |> Repo.update!()

      answer = call(:get, thread_path(c.thread.id, "/ledger"))
      assert %{"guard" => guard, "ledger" => ledger} = json_response(answer, 200)
      assert card.ref in Enum.map(ledger["holds"], & &1["ref"])
      assert length(ledger["holds"]) == 2
      refute Enum.any?(ledger["holds"], &is_map_key(&1["payload"], "cwd"))

      assert Enum.sort(for row <- ledger["commitments"], do: row["id"]) ==
               Enum.sort([beds.promise.id, own.promise.id])

      assert Enum.sort(for row <- guard["watches"], do: row["id"]) ==
               Enum.sort([beds.watch.id, own.watch.id])

      assert [%{"id" => id}] = guard["pr_watches_list"]
      assert id == pr.id
      assert %{"active_watches" => 2, "pr_watches" => 1, "next_run_at" => next} = guard
      # The closed project's watch and routine fire first, which nothing here says.
      assert next == DateTime.to_iso8601(beds.watch.next_run_at)

      for row <- [shut.watch, shut.promise, shut.schedule, shut_pr],
          do: refute(answer.resp_body =~ row.id)

      refute answer.resp_body =~ "Quillfeather watch"
      refute answer.resp_body =~ "Quillfeather plan"

      # Its buttons run on what it lists alone.
      act = &call(:post, thread_path(c.thread.id, "/act/inspector"), %{"do" => &1, "id" => &2})
      assert act.("stop", shut.watch.id).status == 422
      assert Repo.reload!(shut.watch).status == :active
      assert act.("done", shut.promise.id).status == 422
      assert act.("stop", beds.watch.id).status == 200
      assert Repo.reload!(beds.watch).status == :cancelled
      assert act.("done", beds.promise.id).status == 200
      # Context stays here, so its buttons do too.
      assert act.("confirm", Ecto.UUID.generate()).status == 422

      stop = &call(:post, "/peer/v1/operator/pr_watches/stop", %{"watch_id" => &1.id})
      assert stop.(shut_pr).status in [403, 410]
      assert Repo.reload!(shut_pr).status == :active
      assert stop.(pr).status == 200

      closed_thread = thread_path(other.id, "/ledger")
      assert call(:get, closed_thread).status == 403

      allow!(["work"], %{shared_projects: "files"})
      assert call(:get, thread_path(c.thread.id, "/ledger")).status == 403
      assert act.("done", own.promise.id).status == 403
      assert stop.(pr!(c, "acme/larkspur", 3)).status in [403, 410]
    end

    test "a decision and a sentence belong to the project, and Undo takes back those alone", c do
      act = &call(:post, thread_path(&1, "/act/#{&2}"), &3)
      said = &%{"text" => &1, "message_id" => Ecto.UUID.generate()}

      facts = fn project ->
        Repo.all(from f in Ontic.Ontology.Fact, where: f.project_id == ^project.id)
      end

      # The closed project knows the same sentence, which nothing here tells.
      closed = Ontic.Threads.get(thread!(c.closed, c.clerk, "Another plan").id)
      page = OnticWeb.ThreadLive.Thread.load(closed.id)

      {:ok, %{change: strange}} =
        OnticWeb.ThreadLive.Act.remember(page, "Water at dawn.", %{"message" => "m-0"})

      decided = act.(c.thread.id, "decide", said.("Hedge: Trim it in May"))

      assert %{"value" => "Hedge: Trim it in May", "change" => change} =
               json_response(decided, 200)

      kept = act.(c.thread.id, "remember", said.("Water at dawn."))
      assert %{"words" => "Remembered" <> _} = json_response(kept, 200)

      assert facts.(c.opened) |> Enum.map(& &1.value) |> Enum.sort() ==
               ["Hedge: Trim it in May", "Water at dawn."]

      assert %{actor_kind: :owner} = Repo.get(Ontic.Ledger.Change, change)

      assert act.(c.thread.id, "undo_saved", %{"change" => strange}).status == 422
      assert act.(c.thread.id, "undo_saved", %{"change" => change}).status == 200

      assert act.(closed.id, "decide", said.("Roof: Slate")).status == 403
      assert act.(closed.id, "remember", said.("The roof is slate.")).status == 403
      assert [%{value: "Water at dawn."}] = facts.(c.closed)

      allow!(["work"], %{shared_projects: "files"})

      for name <- ~w(decide remember),
          do: assert(act.(c.thread.id, name, said.("Hedge: No")).status == 403, name)
    end

    @tag spec: ["ontic.access.req.shared_project", "ontic.web.threads.req.linked_owner_words"]
    test "a plain sentence that decides is saved in the project, once, with Undo", c do
      id = start!(c.pm)
      say = &call(:post, thread_path(c.pm.slug, "/send"), Map.put(&1, "message_id", &2))
      words = %{"text" => "We're going with cedar."}

      assert %{"session_id" => ^id, "saved" => saved} = json_response(say.(words, "m-1"), 200)
      assert %{"value" => "We're going with cedar.", "change" => change} = saved
      assert %{actor_kind: :owner} = Repo.get(Ontic.Ledger.Change, change)
      kept = from f in Ontic.Ontology.Fact, where: f.value_text == "We're going with cedar."
      assert [%{project_id: project, retired_at: nil}] = Repo.all(kept)
      assert project == c.opened.id
      await_status(id, :idle)

      again = json_response(say.(words, "m-1"), 200)
      assert again["outcome"] == "duplicate"
      refute again["saved"]

      undo = call(:post, thread_path(c.pm.slug, "/act/undo_saved"), %{"change" => change})
      assert undo.status == 200
      assert [%{retired_at: %DateTime{}}] = Repo.all(kept)

      # Neither an agent's words nor a sentence that only thinks about it decides.
      for {more, mid} <- [
            {%{"starter" => "Codex"}, "m-2"},
            {%{"text" => "Maybe cedar."}, "m-3"}
          ] do
        refute json_response(say.(Map.merge(words, more), mid), 200)["saved"]
        await_status(id, :idle)
      end

      allow!(["work"], %{shared_projects: "files"})
      refute json_response(say.(words, "m-4"), 200)["saved"]
      assert length(Repo.all(kept)) == 1
    end

    @tag spec: ["ontic.access.req.shared_project", "ontic.web.threads.req.linked_facts"]
    test "a fact that an answer cites opens, and none of a closed project or of no project", c do
      ref = &Repo.get!(Ontic.Ontology.Fact, &1).ref
      mine = ref.(fact!(c.opened, c.opened, "The hedge"))
      about = ref.(fact!(c.opened, c.closed, "Quillfeather wall"))
      shut = ref.(fact!(c.closed, c.closed, "Quillfeather roof"))

      {:ok, node} =
        Ontic.Ontology.create_node(:owner, %{
          kind: :decision,
          name: "Quillfeather loose",
          domain: :personal
        })

      {:ok, %{fact: %{ref: loose}}} =
        Ontic.Ontology.assert(:owner, %{subject_id: node.id, predicate: "status", value: "open"})

      id = start!(c.pm)
      stream = stream!(c.pm.slug)
      sent_until("event: page")
      cites = Enum.map_join([mine, about, shut, loose], " ", &"[[#{&1}]]")

      call(:post, thread_path(c.pm.slug, "/send"), %{
        "text" => "!reply See #{cites}",
        "message_id" => "m-cites"
      })

      sent = sent_until("The hedge: trimmed")
      await_status(id, :idle)
      refute sent =~ "Quillfeather"
      FleetStreamAdapter.stop(stream)

      read = &call(:get, thread_path(c.pm.slug, "/facts/" <> &1))
      assert %{"statement" => "The hedge" <> _} = json_response(read.(mine), 200)

      unknown = read.("f-zzzzzzz")
      assert unknown.status == 404

      for hidden <- [about, shut, loose] do
        assert %{status: 404, resp_body: body} = read.(hidden)
        assert body == unknown.resp_body
      end

      allow!(["work"], %{shared_projects: "files"})
      assert read.(mine).status == 403
      stream = stream!(c.pm.slug)
      sent_until("event: page")
      words = %{"text" => "!reply Again [[#{mine}]] stands", "message_id" => "m-again"}
      call(:post, thread_path(c.pm.slug, "/send"), words)
      refute sent_until(~s("status":"idle"), sent_until("stands")) =~ "The hedge: trimmed"
      FleetStreamAdapter.stop(stream)
    end

    test "a side question runs beside the thread, and its stream carries the answer", c do
      stream = stream!(c.thread.id)
      assert sent_until("event: page") =~ ~s("commands")
      ask = &call(:post, thread_path(&1, "/act/side_ask"), %{"question" => "How many beds?"})
      answer = json_response(ask.(c.thread.id), 200)
      assert %{"thread_id" => id, "turns" => [%{"question" => "How many beds?"}]} = answer
      assert id == c.thread.id
      assert sent_until("How many beds?") =~ "event: side"

      closed = thread!(c.closed, c.clerk, "Another plan")
      assert ask.(closed.id).status == 403
      assert Runtime.SideChat.whereis(closed.id) == nil

      assert call(:post, thread_path(c.thread.id, "/act/side_close")).status == 200
      assert Runtime.SideChat.whereis(c.thread.id) == nil
      FleetStreamAdapter.stop(stream)

      allow!(["work"], %{shared_projects: "files"})
      assert ask.(c.thread.id).status == 403
    end

    # A project decision that waits in the Ledger, as two claims about it disagree.
    defp disputed!(project, about, name) do
      id = fact!(project, about, name)

      {:ok, _fact} =
        Ontic.Ledger.transact({:system, :test}, "A fixture", fn _change ->
          Ontic.Ontology.Fact
          |> Repo.get!(id)
          |> Ecto.Changeset.change(status: :conflict)
          |> Repo.update()
        end)
    end

    test "no decision about a thing of a closed project is in the Ledger or its counts", c do
      {:ok, _} = Projects.update(:owner, c.opened, %{lead_agent_id: c.pm.id})
      row = waiting!(c.pm, nil, c.opened)
      card = decision!(row)
      hidden = decision!(row, %{topic: "Quillfeather roof", project: c.closed})
      fact!(c.opened, c.opened, "The gate")
      disputed!(c.opened, c.opened, "The hedge")
      disputed!(c.opened, c.closed, "Quillfeather wall")

      # Here the owner reads all four.
      thread = OnticWeb.ThreadLive.Thread.load(c.pm.slug)
      {_guard, _workers, here} = OnticWeb.ThreadGuard.load_all(thread, :all)
      assert length(here.holds) == 2
      assert length(here.decisions) == 2

      answer = call(:get, thread_path(c.pm.slug, "/ledger"))
      assert %{"ledger" => ledger} = json_response(answer, 200)
      assert [%{"ref" => ref}] = ledger["holds"]
      assert ref == card.ref
      assert [%{"subject" => %{"name" => "The hedge"}}] = ledger["decisions"]
      refute answer.resp_body =~ "Quillfeather"
      refute answer.resp_body =~ hidden.id

      stream = stream!(c.pm.slug)
      assert sent_until(~s("waiting":)) =~ ~s("waiting":2)
      FleetStreamAdapter.stop(stream)
    end

    test "the header counts what waits in its Ledger, and nothing of a closed project", c do
      decision!(waiting!(c.pm, c.thread, c.opened))
      guard!(c, "Beds", c.opened)
      guard!(c, "Quillfeather", c.closed)
      stream = stream!(c.thread.id)
      sent = sent_until("event: counts")
      sent = if sent =~ ~s("active_watches"), do: sent, else: sent_until("active_watches", sent)
      assert sent =~ ~s("waiting":1)
      assert sent =~ ~s("active_watches":1)
      assert sent =~ ~s("failed":1)
      assert sent =~ ~s("routines":1)
      refute sent =~ ~s("autonomy")
      FleetStreamAdapter.stop(stream)
    end

    test "opens the thread of a helper, and none that works for a closed project", c do
      open = helper!(c, "Measures the wall", c.opened)
      closed = helper!(c, "Quillfeather helper", c.closed)
      read = &call(:get, thread_path(&1.id)).status
      assert read.(open) == 200
      assert read.(closed) == 403

      allow!(["work"], %{shared_projects: "files"})
      assert read.(open) == 403
    end
  end

  test "its page has the words and no button that is refused", c do
    thread = thread!(c.opened, c.pm, "A plan")
    page = call(:get, thread_path(thread.id)) |> json_response(200)

    assert %{
             "name" => "A plan",
             "shared" => true,
             "takes" => ["files"],
             "switch" => nil,
             "permission" => nil,
             "watch" => nil,
             "may_lead" => false,
             "cwd" => nil,
             "project" => %{"slug" => "larkspur", "domain" => "personal"}
           } = page["thread"]

    assert call(:get, thread_path(c.pm.slug)).status == 200
    assert call(:get, thread_path(c.clerk.slug)).status == 403

    {:ok, _} = Projects.update_autonomy(:owner, c.opened, %{"linked_messages" => false})
    assert call(:get, thread_path(thread.id)).status == 403
  end

  @tag leak: 4
  test "a move into the project names no folder that it came from", c do
    thread = thread!(c.opened, c.pm, "A plan")
    at = DateTime.utc_now()

    for {cwd, project, n} <- [
          {"/tmp/quillfeather/notes", nil, 0},
          {"/tmp/one", c.opened.id, 1},
          {"/tmp/quillfeather/more", nil, 2},
          {"/tmp/two", c.opened.id, 3}
        ] do
      session!(c.pm, %{
        thread_id: thread.id,
        project_id: project,
        cwd: cwd,
        status: :ended,
        end_reason: :finished,
        started_at: DateTime.add(at, n - 60)
      })
    end

    answer = call(:get, thread_path(thread.id))
    assert answer.status == 200
    refute answer.resp_body =~ "quillfeather"
  end

  @tag leak: 1
  test "the live stream carries the words, and no name or output of a subagent", c do
    id = start!(c.pm)
    stream = stream!(c.pm.slug)
    assert sent_until("event: page") =~ ~s("shared":true)

    work = %{work_id: "w-1", kind: :subagent, name: "Quillfeather import", summary: "It says so"}
    stamped = %{seq: 1_000, at: DateTime.utc_now(), event: {:work_started, work}}
    send(stream.pid, {:session, id, {:event, stamped}})
    sent = sent_until(~s("works":true))
    :ok = Runtime.send_message(id, "m-1", "Hello", [])
    sent = sent_until(~s("status":"idle"), sent)
    assert sent =~ ~s("text":"Working")
    refute sent =~ "Quillfeather"
    refute sent =~ "It says so"
    FleetStreamAdapter.stop(stream)
  end

  @tag leak: 20
  @tag leak: 1
  test "the live stream of a link with the steps says what runs and what is thought", c do
    allow!(["work"], %{shared_projects: "full"})
    id = start!(c.pm)
    stream = stream!(c.pm.slug)
    page = sent_until("event: page")
    assert page =~ ~s("shared":true)
    assert page =~ ~s("mode":)
    assert page =~ ~s("health":{)
    refute page =~ ~s("commands":)

    work = %{work_id: "w-1", kind: :subagent, name: "Beds import", summary: "It says so"}
    stamped = %{seq: 1_000, at: DateTime.utc_now(), event: {:work_started, work}}
    send(stream.pid, {:session, id, {:event, stamped}})
    assert sent_until(~s("works":true)) =~ "Beds import"
    FleetStreamAdapter.stop(stream)
  end

  test "a message that waited under a closed project is not shown or sent after the way back",
       c do
    thread = thread!(c.opened, c.pm, "A plan")
    session = session!(c.pm, %{thread_id: thread.id, project_id: c.opened.id})
    assert call(:get, thread_path(thread.id)).status == 200
    {:ok, there} = Threads.attach_project(thread, c.closed)

    Repo.insert!(%Ontic.Runtime.Inbox.Row{
      session_id: session.id,
      message_id: "m-1",
      by: :owner,
      text: "Quillfeather is sold"
    })

    {:ok, _back} = Threads.attach_project(there, c.opened)

    for {method, rest} <- [get: "", get: "/stream", post: "/send", post: "/stop"] do
      answer =
        call(method, thread_path(thread.id, rest), %{"text" => "Hi", "message_id" => "m-2"})

      assert answer.status == 403, rest
      refute answer.resp_body =~ "uillfeather"
    end

    refute thread.id in Enum.map(shared(snapshot(), "agents"), & &1["slug"])
  end

  test "an event or a field that nobody listed stays here" do
    alias OnticWeb.ThreadLive.Remote, as: Page
    entry = %{"id" => "you-1", "type" => "you", "text" => "Hi", "secret" => 1}

    page = %{
      "thread" => %{"slug" => "a", "cwd" => "/tmp", "secret" => 1, "record" => nil},
      "entries" => [entry, %{"id" => "x", "type" => "secret"}],
      "live" => %{"text" => "Reading", "waiting" => false, "works" => true, "secret" => 1},
      "ended" => nil,
      "side" => %{"secret" => 1},
      "mode" => "run_free",
      "status" => "idle",
      "secret" => 1
    }

    told = Page.opened_json("page", page)
    assert [%{"text" => "Hi"}] = told["entries"]
    refute inspect(told) =~ "secret"
    refute inspect(told) =~ "run_free"
    refute Page.opened_json("status", page) |> inspect() =~ ~r/secret|run_free/
    assert Page.opened_json("usage", %{"profile" => "work"}) == nil
    assert Page.opened_json("later", %{}) == nil

    # The card of a swarm that the thread started goes along with the steps of a turn alone.
    card = %{"id" => "swarm-1", "type" => "system", "text" => "Started", "inner" => true}
    card = Map.merge(card, %{"swarm" => %{"id" => "s"}, "secret" => 1})

    entries =
      &Page.opened_json("entries", %{"entries" => [card], "live" => nil}, [], &1)["entries"]

    assert entries.(:files) == []
    assert entries.(:full) == [Map.delete(card, "secret")]
    counts = %{"active" => 1, "preview" => "ready", "autonomy" => %{}, "waiting" => 2}
    assert Page.opened_json("counts", counts, [], :full) == Map.delete(counts, "autonomy")
    assert Page.opened_json("counts", counts, [], :files) == nil
  end

  test "a file that stays here is named with where it opens, never a broken picture" do
    alias OnticWeb.ThreadLive.Remote, as: Page
    here = "Opens on #{Ontic.Instances.name()} only"
    [mine, theirs] = for id <- ["a", "b"], do: %{id: id, name: id <> ".png"}
    folder = %{name: "trees/plan.md", from: 1, to: 2}
    you = %{"id" => "you-1", "type" => "you", "text" => "Look", "attachments" => [mine, theirs]}

    shown =
      Page.entry_json(%{type: :images, id: "images-1", images: [mine, theirs]}) ++
        Page.entry_json(%{type: :files, id: "files-1", files: [folder]})

    told = Page.opened_json("entries", %{"entries" => [you | shown], "live" => nil}, ["a"])
    assert [%{"attachments" => [^mine], "text" => text}, pictures, file] = told["entries"]
    assert text == "Look\n\n#{here}: b.png"
    assert %{"type" => "system", "text" => words} = pictures
    assert words == here <> ": 2 pictures"
    assert file["files"] == [%{"name" => "plan.md", "lines" => 2}]

    # One that is not stored yet, as while Ontic updates, is only named.
    kept = %{you | "attachments" => [theirs]} |> Map.put("kept", "Sends after the update")
    assert Page.opened_json("plan", %{"plan" => [%{"content" => "Read"}]}) == nil
    told = Page.opened_json("entries", %{"entries" => [kept], "live" => nil}, [])
    assert [%{"text" => "Look\n\nAttached: b.png", "attachments" => []}] = told["entries"]
  end

  @tag leak: 2
  test "a side question asked here goes to no linked machine", c do
    id = start!(c.pm)
    stream = stream!(c.pm.slug)
    sent_until("event: page")

    topic = OnticWeb.ThreadLive.Thread.topic(OnticWeb.ThreadLive.Thread.load(c.pm.slug))
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, :side_chat})
    send(stream.pid, {:side_chat, "s-1", %{}})
    :ok = Runtime.send_message(id, "m-1", "Hello", [])
    refute sent_until(~s("status":"idle")) =~ "event: side"
    FleetStreamAdapter.stop(stream)
  end

  @tag leak: 6
  test "an open stream ends when the project is closed or its agent takes a closed one", c do
    # An agent of its own for each, since one that led a closed project or worked there stays closed.
    for {close, n} <-
          Enum.with_index([
            fn _pm ->
              Projects.update_autonomy(:owner, c.opened, %{"linked_messages" => false})
            end,
            fn pm -> Projects.update(:owner, c.closed, %{lead_agent_id: pm.id}) end,
            # Nothing is told of this one, so the next heartbeat finds it.
            fn pm -> {:ok, session!(pm, %{project_id: c.closed.id, status: :ended})} end
          ]) do
      {:ok, _} = Projects.update_autonomy(:owner, c.opened, %{"linked_messages" => true})
      pm = agent!("larkspur-pm-#{n}", c.opened)
      stream = stream!(pm.slug)
      sent_until("event: page")
      {:ok, _} = close.(pm)
      assert {:ok, %{status: 200}} = ends?(stream)
    end
  end

  test "it stays open over a rename and a settle", c do
    thread = thread!(c.opened, c.pm, "A plan")
    stream = stream!(thread.id)
    sent_until("event: page")

    {:ok, _} =
      OnticWeb.ThreadLive.Act.run(OnticWeb.ThreadLive.Thread.load(thread.id), "rename", %{
        "title" => "A better plan"
      })

    OnticWeb.Live.Shell.moved(Threads.get(thread.id))
    assert sent_until("A better plan") =~ "event: thread"

    {:ok, _} =
      OnticWeb.ThreadLive.Act.run(OnticWeb.ThreadLive.Thread.load(thread.id), "settle", %{})

    OnticWeb.Live.Shell.moved(Threads.get(thread.id))
    assert Task.yield(stream, 200) == nil
    FleetStreamAdapter.stop(stream)
  end

  test "the owner writes to it, and an agent there sends it no file", c do
    id = start!(c.pm)
    send = &call(:post, thread_path(c.pm.slug, "/send"), &1)
    message = %{"text" => "Ship it", "message_id" => "m-1"}
    assert %{"session_id" => ^id} = send.(message) |> json_response(200)
    await_status(id, :idle)

    for more <- [%{"attachments" => [%{"id" => "x", "name" => "a.log"}]}, %{"picture" => %{}}] do
      assert %{"error" => error} =
               message
               |> Map.merge(more)
               |> Map.merge(%{"message_id" => "m-2", "starter" => "Some agent"})
               |> send.()
               |> json_response(422)

      assert error =~ "takes no files from your machine"
    end
  end

  test "the owner's files go in and are read back, and no other file of the thread is", c do
    id = start!(c.pm)

    attach = fn slug, bytes, name ->
      build_conn()
      |> put_req_header("x-ontic-peer", "annex")
      |> put_req_header("authorization", "Bearer operator-key")
      |> put_req_header("content-type", "application/octet-stream")
      |> dispatch(OnticWeb.AgentEndpoint, :post, thread_path(slug, "/files?name=#{name}"), bytes)
    end

    read = &call(:get, "/peer/v1/operator/files/" <> &1)
    file = c.pm.slug |> attach.("line one", "run.log") |> json_response(200)
    # Nothing is read that no message of the owner's holds.
    assert read.(file["id"]).status == 403

    png = Base.encode64(Ontic.Parts.SnapStub.png())
    picture = %{"name" => "page.png", "png" => png}
    message = %{"text" => "Look", "attachments" => [file], "picture" => picture}
    path = thread_path(c.pm.slug, "/send")
    stream = stream!(c.pm.slug)
    sent_until("event: page")
    assert call(:post, path, Map.put(message, "message_id", "m-1")).status == 200

    # The files come once the message is stored, and until then their names do.
    said = sent_until(~s("name":"page.png"))
    refute said =~ "Opens on"

    [data | _older] =
      Regex.scan(~r/data: (.*)\n/, said, capture: :all_but_first) |> Enum.reverse()

    FleetStreamAdapter.stop(stream)
    await_status(id, :idle)

    refs =
      for entry <- Jason.decode!(data)["entries"], file <- entry["attachments"] || [], do: file

    assert refs |> Enum.map(& &1["name"]) |> Enum.sort() == ["page.png", "run.log"]
    assert read.(file["id"]).resp_body == "line one"
    assert Enum.all?(refs, &(read.(&1["id"]).status == 200))

    # What an agent left beside them, or a program sent in the owner's name.
    session = Repo.get!(Ontic.Sessions.Session, id)
    scope = Ontic.Attachments.scope(session)

    {:ok, theirs} =
      Ontic.Attachments.put(scope, Ontic.Parts.SnapStub.png() <> "x", "theirs.png", nil)

    for {by, more, n} <- [{:peer, %{}, 1}, {:owner, %{"starter" => "Some agent"}, 2}] do
      images = [Map.new(theirs, fn {key, value} -> {to_string(key), value} end)]

      Repo.insert!(%Ontic.Runtime.Inbox.Row{
        session_id: id,
        message_id: "theirs-#{n}",
        by: by,
        text: "Look",
        attachments: Map.put(more, "images", images)
      })
    end

    assert read.(theirs.id).status == 403

    # A closed project takes none and shows none, also of what it showed before.
    assert attach.(c.clerk.slug, "x", "x.log").status == 403
    {:ok, _} = Projects.update_autonomy(:owner, c.opened, %{"linked_messages" => false})
    assert read.(file["id"]).status == 403
    assert attach.(c.pm.slug, "x", "x.log").status == 403
  end

  test "an agent's waiting message is not the owner's to take back or send now", c do
    id = start!(c.pm)
    :ok = Runtime.send_message(id, "m-1", "!hang", [])
    await_status(id, :running)
    from = %{session_id: Ecto.UUID.generate(), name: "Quillfeather PM", via: "messages.send"}
    :ok = Runtime.send_peer(id, "From an agent", from, message_id: "m-2")
    :ok = Runtime.send_message(id, "m-3", "From the owner", [])

    cancel = &call(:post, thread_path(c.pm.slug, "/cancel"), %{"message_id" => &1})
    assert json_response(cancel.("m-2"), 200) == %{"outcome" => "gone"}
    now = call(:post, thread_path(c.pm.slug, "/act/send_now"), %{"message_id" => "m-2"})
    assert json_response(now, 422)["error"] == "That message is no longer queued."
    assert "m-2" in Enum.map(Runtime.Inbox.waiting(id), & &1.message_id)
    assert %{"text" => "From the owner"} = json_response(cancel.("m-3"), 200)
  end

  test "a message starts a lead with no session, and no worker that ended", c do
    message = %{"text" => "Ship it", "message_id" => "m-1"}

    assert %{"session_id" => id} =
             call(:post, thread_path(c.pm.slug, "/send"), message) |> json_response(200)

    assert Repo.get!(Ontic.Sessions.Session, id).agent_id == c.pm.id

    ref = "adhoc-" <> Ecto.UUID.generate()
    ended = %{project_id: c.opened.id, status: :ended, end_reason: :finished, domain: :work}
    session = Ontic.WorkersHelpers.worker_session!(ref, ended)

    Ontic.WorkersHelpers.insert_worker!(%{
      ticket_ref: ref,
      session_id: session.id,
      project_id: c.opened.id,
      status: :started,
      mode: :prompt,
      repo: "home/repo"
    })

    assert call(:get, thread_path(ref)).status == 200
    answer = call(:post, thread_path(ref, "/send"), %{message | "message_id" => "m-2"})
    assert %{"error" => _} = json_response(answer, 422)

    assert Repo.aggregate(from(s in Ontic.Sessions.Session, where: s.ticket_ref == ^ref), :count) ==
             1
  end

  describe "the snapshot" do
    setup c do
      thread = thread!(c.opened, c.pm, "A plan")
      {:ok, _} = Projects.update(:owner, c.opened, %{lead_agent_id: c.pm.id})
      session!(c.pm, %{thread_id: thread.id, project_id: c.opened.id})
      other = thread!(c.closed, c.clerk, "Quillfeather plan")
      session!(c.clerk, %{thread_id: other.id, project_id: c.closed.id})
      {:ok, thread: thread, other: other}
    end

    defp snapshot(params \\ %{"shared" => "1"}) do
      answer = call(:get, "/peer/v1/snapshot", params)
      assert answer.status == 200
      refute String.downcase(answer.resp_body) =~ "quillfeather"
      Jason.decode!(answer.resp_body)
    end

    defp shared(snapshot, list), do: Enum.filter(snapshot[list], &(&1["shared"] == true))

    test "names the opened project, its lead and its threads, marked and personal", c do
      snapshot = snapshot()

      assert [
               %{
                 "slug" => "larkspur",
                 "domain" => "personal",
                 "lead" => %{"slug" => "larkspur-pm"}
               } = lead
             ] =
               shared(snapshot, "leads")

      assert Map.keys(lead) == ~w(domain lead name rail_pinned shared slug)
      rows = shared(snapshot, "agents")
      assert c.thread.id in Enum.map(rows, & &1["slug"])

      leads = Map.new(rows, &{&1["slug"], &1["lead"]})
      assert leads == %{c.pm.slug => true, c.thread.id => false}

      for row <- rows do
        assert %{"domain" => "personal", "project_slug" => "larkspur"} = row

        for field <- ~w(session_id repo no_repo starter_name opener moved_to active_descendants
                        completed_24h completed_3h completed_7d helpers),
            do: refute(is_map_key(row, field), field)
      end

      assert Enum.all?(snapshot["agents"] -- rows, &(&1["domain"] == "work"))

      # An older Ontic does not ask for it, and one that closes it has nothing left to show.
      assert shared(snapshot(%{}), "agents") == []
      assert shared(snapshot(%{}), "leads") == []
      {:ok, _} = Projects.update_autonomy(:owner, c.opened, %{"linked_messages" => false})
      refute Jason.encode!(snapshot()) =~ "arkspur"
    end

    @tag leak: 7
    test "a parent and a starter of a closed project go unnamed", c do
      c.thread
      |> Ecto.Changeset.change(
        parent_thread_id: c.other.id,
        opener: "thread:" <> c.other.id,
        started_by: :agent,
        starter_name: "quillfeather-pm agent"
      )
      |> Repo.update!()

      row = Enum.find(shared(snapshot(), "agents"), &(&1["slug"] == c.thread.id))
      assert row
      refute is_map_key(row, "parent_thread_slug")
    end

    @tag leak: 8
    test "an agent that also leads a closed project has no row and leads nothing there", c do
      {:ok, _} = Projects.update(:owner, c.closed, %{lead_agent_id: c.pm.id})
      snapshot = snapshot()
      assert shared(snapshot, "agents") == []
      assert [%{"slug" => "larkspur", "lead" => nil}] = shared(snapshot, "leads")
    end

    @tag leak: 9
    test "a lead of a closed project is not named, also not by its untitled thread", c do
      {:ok, project} = Projects.update(:owner, c.opened, %{lead_agent_id: c.clerk.id})
      assert [%{"lead" => nil}] = shared(snapshot(), "leads")

      thread = thread!(c.opened, c.pm, nil)
      {:ok, _} = Projects.update(:owner, project, %{lead_thread_id: thread.id})
      assert [%{"lead" => nil}] = shared(snapshot(), "leads")
    end

    test "the general agent can lead a closed project too, which then goes unnamed", c do
      plain = Agents.get(Threads.plain_slug())
      other = thread!(c.closed, plain, "Quillfeather lead")
      thread = thread!(c.opened, plain, "Larkspur lead")

      for {thread, project} <- [{other, c.closed}, {thread, c.opened}] do
        lead = %{lead_agent_id: plain.id, lead_thread_id: thread.id}
        {:ok, _} = Projects.update(:owner, project, lead)
        session!(plain, %{thread_id: thread.id, project_id: project.id, status: :idle})
      end

      # Its own chat is of no project, though it leads two.
      session!(plain, %{status: :idle})
      snapshot = snapshot()
      assert thread.id in Enum.map(shared(snapshot, "agents"), & &1["slug"])
      refute plain.slug in Enum.map(shared(snapshot, "agents"), & &1["slug"])
      assert [%{"lead" => %{"slug" => slug}}] = shared(snapshot, "leads")
      assert slug == thread.id
      assert call(:get, thread_path(thread.id)).status == 200
      assert call(:get, thread_path(other.id)).status == 403
      refute call(:get, thread_path(plain.slug)).resp_body =~ "uillfeather"
    end

    defp waiting!(agent, thread, project) do
      session =
        session!(agent, %{
          thread_id: thread && thread.id,
          project_id: project.id,
          status: :waiting
        })

      %{agent_id: agent.id, session_id: session.id, project_id: project.id, turn: 1}
    end

    defp decision!(row, attrs \\ %{}) do
      {:ok, hold} =
        Holds.open_decision_ask(
          row,
          Map.merge(
            %{
              topic: "The hedge",
              question: "Trim it?",
              options: [%{"label" => "Yes"}, %{"label" => "No"}]
            },
            attrs
          )
        )

      hold
    end

    defp decided!(hold) do
      {:ok, _kept} = Holds.answer_decision(hold.id, "Yes")
      {:ok, _sent} = Holds.send_answer(hold.id, DateTime.add(DateTime.utc_now(), 60))
      hold
    end

    defp tool!(row) do
      call = %Runtime.Gate.Call{tool: "Bash", command: "git push --force", cwd: "/srv/larkspur"}
      {:ok, hold} = Holds.open_tool(row, call, :remote_delete, Ecto.UUID.generate())
      hold
    end

    defp draft!(row, cites, n \\ 900) do
      {:ok, {_change, hold}} =
        Ontic.Ledger.transact({:system, :test}, "A fixture", fn _change ->
          {:ok,
           Repo.insert!(%Holds.Hold{
             n: n,
             ref: "h-#{n}",
             kind: :draft,
             agent_id: row.agent_id,
             session_id: row.session_id,
             project_id: row.project_id,
             target: "Sam",
             tool: "slack_post",
             payload: %{"kind" => "message", "text" => "The hedge is trimmed."},
             cites: cites
           })}
        end)

      hold
    end

    defp fact!(project, about \\ nil, name \\ "The hedge") do
      {:ok, node} =
        Ontic.Ontology.create_node(:owner, %{
          kind: :decision,
          name: name,
          project_id: (about || project).id
        })

      {:ok, %{fact: fact}} =
        Ontic.Ontology.assert(:owner, %{
          subject_id: node.id,
          predicate: "status",
          value: "trimmed",
          project_id: project.id
        })

      fact.id
    end

    defp answer(id, kind, decision, more \\ %{}) do
      item = Enum.find(shared(snapshot(), "waiting"), %{}, &(&1["id"] == id))
      body = Map.merge(%{"decision" => decision, "digest" => item["digest"]}, more)
      call(:post, "/peer/v1/operator/approvals/#{kind}/#{id}", body)
    end

    # The seeds leave a step of their own waiting.
    defp asks(params \\ %{"shared" => "1"}),
      do: Enum.reject(snapshot(params)["waiting"], &(&1["kind"] == "handover"))

    defp presence(slug),
      do: Enum.find_value(snapshot()["agents"], &(&1["slug"] == slug && &1["presence"]))

    @tag spec: "ontic.attention.remote_approvals"
    test "lists what its threads ask, and takes the owner's answer", c do
      thread = thread!(c.opened, c.pm, "A plan")
      row = waiting!(c.pm, thread, c.opened)
      helper = %{kind: :helper, parent_session_id: row.session_id, project_id: c.opened.id}
      helper = session!(c.pm, helper)

      about = [
        %{
          "kind" => "image",
          "id" => "personal-1.png",
          "name" => "hedge.png",
          "path" => "/srv/trees/hedge.png"
        },
        %{"kind" => "link", "url" => "https://example.com/hedge", "name" => "example.com/hedge"}
      ]

      decision = "decision-" <> decision!(row, %{about: about}).ref
      tool = "hold-" <> tool!(%{row | session_id: helper.id}).ref
      draft = "hold-" <> draft!(row, []).ref

      listed = shared(snapshot(), "waiting")
      assert Enum.sort(for w <- listed, do: w["id"]) == Enum.sort([decision, tool, draft])
      assert Enum.all?(listed, &(&1["domain"] == "personal" and &1["thread"] == thread.id))
      assert presence(thread.id) == "waiting"

      # What it shows goes along, and where that lies here does not.
      asked = Enum.find(listed, &(&1["id"] == decision))
      shown = Enum.map(about, &Map.delete(&1, "path"))
      assert asked["detail"]["hold"]["payload"]["about"] == shown
      # A reader that does not know shared projects hears nothing of it.
      assert asks(%{}) == []

      assert json_response(answer(decision, "decision_ask", "decide", %{"choice" => "Yes"}), 200)
      assert json_response(answer(tool, "tool_hold", "deny", %{"note" => "Not today"}), 200)
      assert Ontic.Holds.Hold.answered?(Holds.get(String.replace(decision, "decision-", "")))
      "hold-" <> ref = tool
      assert %{status: :denied} = Holds.get(ref)

      assert Repo.exists?(
               from ch in Ontic.Ledger.Change,
                 where: ch.actor_kind == :owner and ch.actor_id == "peer:annex"
             )

      # A second tap still hears that it was decided.
      assert %{"outcome" => "already"} =
               json_response(answer(tool, "tool_hold", "approve"), 200)
    end

    @tag spec: "ontic.runtime.own_servers.linked"
    test "one call of an own server is answered from there, the whole server is not", c do
      thread = thread!(c.opened, c.pm, "A plan")
      row = waiting!(c.pm, thread, c.opened)

      own = fn ->
        call = %Runtime.Gate.Call{
          tool: "mcp__mail__send",
          mcp_tool: "send",
          server: "mail",
          own?: true,
          source: "user"
        }

        {:ok, hold} = Holds.open_tool(row, call, nil, Ecto.UUID.generate(), true)
        assert Holds.thread_server(hold) == "mail"
        hold
      end

      hold = own.()
      id = "hold-" <> hold.ref
      assert [%{"id" => ^id, "detail" => %{"hold" => shown}}] = asks()
      refute is_map_key(shown["payload"], "own_server")
      refute inspect(shown) =~ "allow_session"

      assert json_response(answer(id, "tool_hold", "allow_session"), 403)["error"] =~ "Do that on"
      assert Holds.get(hold.ref).status == :pending
      assert json_response(answer(id, "tool_hold", "approve"), 200)["outcome"] == "decided"
      assert %{status: :approved, result: result} = Holds.get(hold.ref)
      refute result == "Allowed in this thread."

      denied = own.()
      assert json_response(answer("hold-" <> denied.ref, "tool_hold", "deny"), 200)
      assert Holds.get(denied.ref).status == :denied
    end

    @tag spec: "ontic.attention.remote_approvals"
    test "a limit is raised over a link of the project's domain, not where it is only opened",
         c do
      {:ok, _} = Ontic.Settings.put_limits(:owner, %{"helper_cap" => 1}, 0)
      row = waiting!(c.pm, thread!(c.opened, c.pm, "A plan"), c.opened)
      session = Repo.get!(Ontic.Sessions.Session, row.session_id)
      limit = %{"setting" => "helper_cap", "label" => "helpers"}
      limit = Map.merge(limit, %{"running" => 0, "needed" => 2, "limit" => 1})
      {:ok, %{hold: ref}} = Holds.open_limit(session, "helpers.council", limit, "limit-digest")
      id = "ask-" <> ref

      assert [%{"id" => ^id, "detail" => %{"hold" => %{"payload" => payload}}}] = asks()
      assert payload["offers"] == ~w(deny allow_once allow_session)
      assert answer(id, "ask", "raise_limit").status == 403
      assert Ontic.Helpers.cap() == 1

      allow!(["personal"])
      row = Ontic.Attention.row(Ontic.Attention.state(fleet: false), id)
      detail = OperatorController.detail(row)
      assert "raise_limit" in detail["hold"]["payload"]["offers"]
      body = %{"decision" => "raise_limit", "digest" => Ontic.Fleet.Remote.digest(detail)}
      assert call(:post, "/peer/v1/operator/approvals/ask/#{id}", body).status == 200
      assert Ontic.Helpers.cap() == 2
      assert Holds.get(ref).status == :approved
    end

    test "a closed project's question is not listed or counted, and takes no answer", c do
      thread = thread!(c.closed, c.clerk, "Another plan")
      hold = tool!(waiting!(c.clerk, thread, c.closed))
      id = "hold-" <> hold.ref

      for shared <- [true, false] do
        {:ok, _} = Projects.update_autonomy(:owner, c.opened, %{"linked_messages" => shared})
        assert asks() == []
        refute Enum.any?(snapshot()["agents"], &(&1["presence"] == "waiting"))

        for kind <- ["tool_hold", "ask"],
            do: assert(json_response(answer(id, kind, "approve"), 410)["error"] == "gone")
      end

      assert Holds.get(hold.ref).status == :pending
    end

    @tag spec: "ontic.web.shell.req.snooze_waiting"
    test "a question is snoozed and brought back from there, one of a closed project not", c do
      until = DateTime.utc_now() |> DateTime.add(1800) |> DateTime.to_iso8601()
      thread = thread!(c.opened, c.pm, "A plan")
      id = "decision-" <> decision!(waiting!(c.pm, thread, c.opened)).ref

      act = fn id, kind, decision, status ->
        path = "/peer/v1/operator/approvals/#{kind}/#{id}"
        json_response(call(:post, path, %{"decision" => decision, "until" => until}), status)
      end

      assert %{"outcome" => "decided"} = act.(id, "decision_ask", "snooze", 200)
      assert asks() == []
      assert presence(thread.id) == "working"
      assert [%{"id" => ^id, "snoozed_until" => away}] = shared(snapshot(), "snoozed")
      assert away != nil

      assert %{"outcome" => "decided"} = act.(id, "decision_ask", "unsnooze", 200)
      assert [%{"id" => ^id}] = asks()
      assert snapshot()["snoozed"] == []

      closed = thread!(c.closed, c.clerk, "Another plan")
      hold = tool!(waiting!(c.clerk, closed, c.closed))
      hidden = "hold-" <> hold.ref
      assert act.(hidden, "tool_hold", "snooze", 410)["error"] == "gone"
      {:ok, 1} = Holds.snooze(:owner, [hold.ref], DateTime.add(DateTime.utc_now(), 1800))
      assert snapshot()["snoozed"] == []
      assert act.(hidden, "tool_hold", "unsnooze", 410)["error"] == "gone"
      assert Holds.Hold.snoozed?(Holds.get(hold.ref))
    end

    test "a thread does not read Waiting on you for what the other machine may not see", c do
      thread = thread!(c.opened, c.pm, "A plan")
      row = waiting!(c.pm, thread, c.opened)
      hidden = "decision-" <> decision!(row, %{project: c.closed}).ref
      cited = "hold-" <> draft!(row, [fact!(c.closed)]).ref
      about = "hold-" <> draft!(row, [fact!(c.opened, c.closed)], 901).ref

      {:ok, {_change, change}} =
        Ontic.Ledger.transact({:system, :test}, "A fixture", fn _change ->
          {:ok,
           Repo.insert!(%Holds.Hold{
             n: 902,
             ref: "h-902",
             kind: :field_change,
             agent_id: row.agent_id,
             session_id: row.session_id,
             project_id: row.project_id,
             target: "Larkspur",
             payload: %{"field" => "domain", "table" => "projects", "to" => "work"}
           })}
        end)

      assert asks() == []
      assert presence(thread.id) == "working"

      for {id, kind} <- [
            {hidden, "decision_ask"},
            {cited, "draft"},
            {about, "draft"},
            {"hold-" <> change.ref, "field_change"}
          ],
          do: assert(json_response(answer(id, kind, "deny"), 410)["error"] == "gone")

      seen = "decision-" <> decision!(row).ref
      assert [%{"id" => ^seen}] = asks()
      assert presence(thread.id) == "waiting"

      {:ok, _} = Projects.update_autonomy(:owner, c.opened, %{"linked_messages" => false})
      assert json_response(answer(seen, "decision_ask", "dismiss"), 410)["error"] == "gone"
    end

    @tag spec: "ontic.access.req.one_domain_link"
    test "a work project's untitled lead thread does not name an agent of a closed one", c do
      {:ok, work} = Projects.create(:owner, %{name: "Bramble", slug: "bramble", domain: :work})
      thread = thread!(work, c.clerk, nil)
      session!(c.clerk, %{thread_id: thread.id, project_id: work.id})
      leads = %{lead_agent_id: c.clerk.id, lead_thread_id: thread.id}
      {:ok, _} = Projects.update(:owner, work, leads)
      hold = tool!(waiting!(c.clerk, thread, work))
      # snapshot/0 refuses the agent's name anywhere in it.
      snapshot = snapshot()
      assert "Another agent" in Enum.map(snapshot["waiting"], & &1["who"])
      lead = Enum.find(snapshot["leads"], &(&1["slug"] == "bramble"))["lead"]
      assert %{"name" => "Bramble"} = lead
      assert Enum.find(snapshot["agents"], &(&1["slug"] == thread.id))["name"] == "Bramble"
      refute call(:get, thread_path(thread.id)).resp_body =~ "uillfeather"

      {:ok, 1} = Holds.snooze(:owner, [hold.ref], DateTime.add(DateTime.utc_now(), 1800))
      assert [%{"who" => "Another agent"}] = snapshot()["snoozed"]
    end

    @tag spec: "ontic.access.req.one_domain_link"
    test "a waiting update does not say how many agents work here" do
      last = %{ok: true, at: DateTime.utc_now(), text: nil, agents: %{worked: 3, going: 1}}
      quiet = Map.merge(Ontic.UpdaterStub.quiet(), %{agents: 4, last: last})
      Ontic.UpdaterStub.install!(quiet)
      Ontic.Updates.Machine.watch()
      Ontic.RuntimeCase.eventually(fn -> Ontic.Updates.Machine.status() != nil end)

      updates = snapshot()["updates"]
      assert %{"work" => "waiting", "agents" => nil, "last" => %{"agents" => nil}} = updates
      assert %{"why" => "quiet", "text" => nil} = updates["waiting"]

      allow!(["work", "personal"])
      both = call(:get, "/peer/v1/snapshot") |> json_response(200)
      assert %{"agents" => n, "last" => %{"agents" => %{"worked" => 3}}} = both["updates"]
      assert is_integer(n)
    end

    @tag spec: "ontic.web.shell.req.machine_tag"
    test "a row says how many watches guard it, only of those the link may see" do
      triage = Repo.get_by!(Projects.Project, slug: "triage")
      pm = Repo.get_by!(Agents.Agent, slug: "triage-pm")
      {:ok, _} = Projects.update(:owner, triage, %{lead_agent_id: pm.id})

      [work, _personal] =
        for domain <- [:work, :personal] do
          Repo.insert!(%Ontic.Watches.Watch{
            domain: domain,
            kind: :interval,
            status: :active,
            target_type: :agent,
            target_id: pm.id,
            interval_seconds: 300,
            next_run_at: DateTime.utc_now(),
            dedupe_key: "guard #{domain}",
            label: "Watch #{domain}"
          })
        end

      count = fn ->
        rows = json_response(call(:get, "/peer/v1/snapshot"), 200)["agents"]
        assert row = Enum.find(rows, &(&1["slug"] == "triage-pm"))
        row["guard_count"]
      end

      assert count.() == 1
      Repo.update!(Ecto.Changeset.change(work, status: :cancelled))
      assert count.() == nil

      allow!(["work", "personal"])
      assert count.() == 1
    end

    @tag spec: ["ontic.web.shell.req.linked_rows", "ontic.web.shell.req.linked_put_away"]
    test "a link with all of it has whole rows, their helpers and what was put away", c do
      plan = thread!(c.opened, c.pm, "A plan")
      asker = session!(c.pm, %{thread_id: plan.id, project_id: c.opened.id, status: :running})

      for {title, project} <- [{"Measures the wall", c.opened}, {"Quill helper", c.closed}] do
        session!(Agents.get("helper"), %{
          kind: :helper,
          parent_session_id: asker.id,
          project_id: project.id,
          title: title,
          domain: :personal,
          status: :running
        })
      end

      for {project, agent, title} <- [{c.opened, c.pm, "Old"}, {c.closed, c.clerk, "Quill old"}] do
        project
        |> thread!(agent, title)
        |> Ecto.Changeset.change(settled_at: DateTime.utc_now())
        |> Repo.update!()
      end

      row = fn snapshot -> Enum.find(snapshot["agents"], &(&1["slug"] == plan.id)) end
      away = fn -> call(:get, "/peer/v1/operator/rows") |> json_response(200) end
      part = row.(snapshot())
      refute part["whole"] || part["helpers"]
      assert snapshot()["put_away"] == %{"settled" => 0, "snoozed" => 0}
      assert away.()["rows"] == []

      allow!(["work"], %{shared_projects: "full"})
      all = snapshot()
      assert %{"whole" => true, "helpers" => [%{"title" => "Measures the wall"}]} = row.(all)
      assert all["put_away"] == %{"settled" => 1, "snoozed" => 0}
      assert [%{"name" => "Old", "whole" => true, "domain" => "personal"}] = away.()["rows"]
      refute Jason.encode!(all) =~ "Quill"
    end

    test "a settled lead is still named, though it has no row", c do
      {:ok, _} = Agents.settle(c.pm)
      snapshot = snapshot()
      refute "larkspur-pm" in Enum.map(snapshot["agents"], & &1["slug"])
      assert [%{"lead" => %{"slug" => "larkspur-pm"}}] = shared(snapshot, "leads")
    end

    @tag leak: 18
    test "to open or close a project tells the linked machines at once", c do
      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Agents.Presence.topic())
      assert Ontic.Agents.Presence.topic() in OnticWeb.Peer.ReadController.local_topics()

      for on? <- [false, true] do
        {:ok, _} = Projects.update_autonomy(:owner, c.opened, %{"linked_messages" => on?})
        assert_receive {:thread_changed, :lead}
      end
    end

    test "the project's page there has no board, no handover and no login", c do
      page = call(:get, "/peer/v1/projects/larkspur") |> json_response(200)
      assert %{"shared" => true, "boards" => [], "handover" => false, "workers" => []} = page
      for key <- ~w(description archived whole), do: refute(is_map_key(page, key))
      assert call(:get, "/peer/v1/operator/projects/larkspur/edit").status in [403, 404]
      assert call(:get, "/peer/v1/projects/#{c.closed.slug}").status == 404
    end
  end

  describe "a link with all of a project" do
    setup do
      allow!(["work"], %{shared_projects: "full"})
    end

    defp of_project(slug, part, params \\ %{}, method \\ :get),
      do: call(method, "/peer/v1/operator/projects/#{slug}/#{part}", params)

    @reads ~w(work facts archived timeline truth sources)

    test "reads its page and its facts, and none about a closed project's thing", c do
      {:ok, _} = Projects.update(:owner, c.opened, %{description: "Beds and borders"})
      page = fn -> call(:get, "/peer/v1/projects/larkspur") |> json_response(200) end
      assert %{"whole" => true, "description" => "Beds and borders"} = page.()

      leads = json_response(call(:get, "/peer/v1/snapshot", %{"shared" => "1"}), 200)["leads"]
      assert %{"shared" => true, "whole" => true} = Enum.find(leads, &(&1["slug"] == "larkspur"))

      mine = fact!(c.opened)

      hidden =
        for {project, about, name} <- [
              {c.opened, c.closed, "A quill"},
              {c.closed, c.closed, "A feather"},
              {c.closed, c.opened, "A nib"}
            ],
            do: fact!(project, about, name)

      rows = &for(row <- json_response(&1, 200)["rows"], do: row["id"])
      assert rows.(of_project("larkspur", "facts", %{"tab" => "facts"})) == [mine]
      assert rows.(of_project("larkspur", "list", %{"list" => "unreviewed"})) == [mine]
      truth = of_project("larkspur", "truth") |> json_response(200)
      assert truth["health"]["unreviewed"] == 1
      timeline = of_project("larkspur", "timeline") |> json_response(200)
      assert [_one] = timeline["entries"]

      ref = &Repo.get!(Ontic.Ontology.Fact, &1).ref
      one = &of_project("larkspur", "fact", %{"ref" => &1})
      assert %{"id" => ^mine} = json_response(one.(ref.(mine)), 200)
      none = json_response(one.("f-none"), 422)
      for id <- hidden, do: assert(json_response(one.(ref.(id)), 422) == none)

      # What it takes to change the project itself stays here.
      for part <- ~w(edit autonomy worktrees accounts backfill),
          do: assert(of_project("larkspur", part).status in [403, 404], part)

      for part <- @reads,
          do: assert(of_project("quillfeather", part).status == 404, part)

      for level <- ~w(messages files) do
        allow!(["work"], %{shared_projects: level})
        refute is_map_key(page.(), "whole")

        for part <- @reads,
            do: assert(of_project("larkspur", part).status in [403, 404], "#{level} #{part}")
      end
    end

    test "lists its archived threads, and none that came from a closed project", c do
      archived = fn thread ->
        {:ok, _} = Threads.archive(thread)
        thread.id
      end

      id = archived.(thread!(c.opened, c.pm, "An old plan"))
      moved = thread!(c.closed, c.clerk, "Another plan")
      {:ok, moved} = Threads.attach_project(moved, c.opened)
      archived.(moved)

      answer = of_project("larkspur", "archived") |> json_response(200)
      assert [%{"id" => ^id}] = answer["threads"]
    end

    test "takes the owner's decision and taps, and no tap on a closed project's fact", c do
      new = %{"title" => "Gate", "text" => "Gate opens at six"}
      assert of_project("larkspur", "decisions", new, :post).status == 200

      assert [%{value: "Gate opens at six"}] =
               Ontic.Ontology.Resolver.agreements(c.opened).current

      assert of_project("quillfeather", "decisions", new, :post).status == 404

      tap = fn id, seen ->
        params = %{"ask" => "confirm", "id" => id, "seen" => seen}
        call(:post, "/peer/v1/operator/memory", params).status
      end

      mine = fact!(c.opened)
      [row] = json_response(of_project("larkspur", "facts", %{"q" => "hedge"}), 200)["rows"]
      assert row["id"] == mine
      assert tap.(mine, row["seen"]) == 200
      assert Repo.get!(Ontic.Ontology.Fact, mine).review == :confirmed

      closed = fact!(c.opened, c.closed, "A quill")
      assert tap.(closed, row["seen"]) == 422
      assert Repo.get!(Ontic.Ontology.Fact, closed).review == :unreviewed
    end

    @tag :tmp_dir
    test "opens the files of its sources, and none of a closed project", c do
      path = Path.join(c.tmp_dir, "beds.txt")

      stored = fn project, words ->
        File.write!(path, words)
        {:ok, %{source: source}} = Ontic.Uploads.store(:owner, project, path, "beds.txt")
        source.id
      end

      mine = stored.(c.opened, "Trim the hedge")
      closed = stored.(c.closed, "Another hedge")
      list = of_project("larkspur", "sources")
      assert list.resp_body =~ mine
      refute list.resp_body =~ closed
      assert of_project("larkspur", "sources/#{mine}").resp_body =~ "Trim the hedge"
      assert of_project("larkspur", "sources/#{closed}").status == 404
    end

    defmodule Boards do
      # A bw that tells the test what it was asked to change.
      @behaviour Ontic.Bw

      @ticket %{"id" => "bed-1", "title" => "Trim the hedge", "status" => "open"}

      @impl Ontic.Bw
      def run(["-C", path | args]) do
        send(Ontic.Env.fetch!(Ontic.Bw)[:test_owner], {:bw, Path.basename(path), hd(args)})
        {:ok, Jason.encode!(if(hd(args) == "history", do: [], else: @ticket))}
      end

      @impl Ontic.Bw
      def url(_path, _id), do: :bare
    end

    # "beds" is of the opened project alone, "nibs" of the closed one, both have "shed", and
    # "desk" is of nobody.
    defp boards!(c) do
      root = Ontic.TestTmp.dir!("shared-boards")

      paths =
        for {name, id} <- [beds: "bed-1", nibs: "nib-1", shed: "shd-1", desk: "dsk-1"] do
          path = root |> Path.join(to_string(name)) |> Ontic.TestTmp.board!()
          board = %{path: path, slug: "#{name}", name: "#{name}", domain: :personal}
          ticket = %{"id" => id, "title" => "A ticket of #{name}", "status" => "open"}
          :ok = Ontic.Bw.Store.put_for_test(board, [ticket])
          {name, path}
        end

      boards = for {_name, path} <- paths, do: {path, :personal}
      Ontic.ToolsHelpers.put_env(Ontic.Bw, impl: Boards, boards: boards, test_owner: self())

      for {project, names} <- [{c.opened, [:beds, :shed]}, {c.closed, [:nibs, :shed]}],
          name <- names,
          do: {:ok, _link} = Projects.BoardLinks.link(project, paths[name])
    end

    @tag spec: "ontic.web.shell.req.linked_tickets"
    test "reads and changes the tickets of its boards, and none of a closed project's", c do
      boards!(c)
      tickets = "/peer/v1/operator/tickets"
      page = fn -> call(:get, "/peer/v1/projects/larkspur") |> json_response(200) end
      assert [%{"slug" => "beds", "domain" => "personal"}] = page.()["boards"]
      work = of_project("larkspur", "work") |> json_response(200)
      assert [%{"slug" => "beds", "linked" => false}] = work["boards"]
      assert %{"linkable" => [], "unlisted" => []} = work

      read = &call(:get, tickets <> &1, Map.put(&2, "domain", "personal"))
      list = json_response(read.("", %{}), 200)
      assert [%{"slug" => "beds", "configured" => true}] = list["boards"]
      assert %{"rows" => [%{"id" => "bed-1"}], "total" => 1} = list
      assert %{"rows" => []} = json_response(call(:get, tickets, %{"domain" => "work"}), 200)

      one = &json_response(read.("/one", %{"board" => &1, "id" => &2}), 200)
      assert %{"ticket" => %{"title" => "A ticket of beds"}} = one.("beds", "bed-1")
      none = one.("no-board", "no-1")

      for {board, id} <- [{"nibs", "nib-1"}, {"shed", "shd-1"}, {"desk", "dsk-1"}],
          do: assert(one.(board, id) == none, board)

      search = fn params ->
        found = call(:get, "/peer/v1/operator/search", Map.put(params, "q", "A ticket of"))
        for %{"id" => id, "shared" => true} <- json_response(found, 200)["tickets"], do: id
      end

      assert search.(%{}) == ["bed-1"]
      assert search.(%{"focus" => "work"}) == []

      change = fn act, board, params ->
        body = %{"act" => act, "board" => board, "domain" => "personal", "params" => params}
        call(:post, tickets <> "/change", body)
      end

      new = %{"title" => "Trim the hedge", "type" => "task", "priority" => "2"}
      assert %{"id" => "bed-1"} = json_response(change.("create", "beds", new), 200)
      assert_received {:bw, "beds", "create"}
      unknown = json_response(change.("create", "no-board", new), 422)

      for board <- ~w(nibs shed desk),
          do: assert(json_response(change.("create", board, new), 422) == unknown)

      # Its domain, and which project has it, are set on this machine.
      assert change.("board_domain", "beds", %{"to" => "work"}).status == 422
      unlink = %{"act" => "unlink_board", "id" => "beds"}
      assert of_project("larkspur", "work", unlink, :post).status == 422
      refute_received {:bw, _board, "create"}

      allow!(["work"], %{shared_projects: "files"})
      assert page.()["boards"] == []
      assert search.(%{}) == []
      assert read.("", %{}).status == 422
      assert change.("create", "beds", new).status == 422
    end
  end
end
