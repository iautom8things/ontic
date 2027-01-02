Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.Peer.SharedProjectAgentsTest do
  # What agents on a machine with a link for work find and write to in the one personal project
  # that the owner opened to it. A closed project sounds like one that does not exist.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.access.req.shared_project"

  import Ecto.Query, only: [from: 2]
  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, FakeHarness, FleetStub, Paths, Projects, Repo, Threads, WorkersHelpers}
  alias Ontic.Runtime.Inbox.Row

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    FleetStub.use_stub!()
    FleetStub.write_key!("annex", "agent-key", :agent_work)
    path = Ontic.Instances.peers_path()
    entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: ["work"]}
    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
    opened = project!("Larkspur")
    {:ok, opened} = Projects.update_autonomy(:owner, opened, %{"linked_messages" => true})
    closed = project!("Quillfeather")
    pm = agent!("larkspur-pm", opened)
    clerk = agent!("quillfeather-pm", closed)
    {:ok, opened: opened, closed: closed, pm: pm, clerk: clerk}
  end

  defp project!(name) do
    {:ok, project} =
      Projects.create(:owner, %{name: name, slug: String.downcase(name), domain: :personal})

    project
  end

  defp agent!(slug, project, name \\ nil) do
    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug,
        name: name || slug <> " agent",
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

    thread
    |> Ecto.Changeset.change(agent_id: agent.id, worktree_branch: "feat/quillfeather-import")
    |> Repo.update!()
  end

  defp worker!(project, title, status) do
    ref = "adhoc-" <> Ecto.UUID.generate()

    session =
      WorkersHelpers.worker_session!(ref, %{
        project_id: project.id,
        status: status,
        end_reason: if(status == :ended, do: :finished),
        domain: :work
      })

    WorkersHelpers.insert_worker!(%{
      ticket_ref: ref,
      title: title,
      session_id: session.id,
      project_id: project.id,
      status: :started,
      mode: :prompt,
      repo: "home/quillfeather",
      worktree: "/tmp/quillfeather"
    })
  end

  defp ask!(agent_id, session_id, project) do
    {:ok, {_change, hold}} =
      Ontic.Ledger.transact({:system, :test}, "A fixture", fn _change ->
        n = System.unique_integer([:positive])

        {:ok,
         Repo.insert!(%Ontic.Holds.Hold{
           n: n,
           ref: "h-#{n}",
           kind: :decision_ask,
           agent_id: agent_id,
           session_id: session_id,
           project_id: project.id,
           target: "The hedge",
           payload: %{"question" => "Trim it?", "options" => [%{"label" => "Yes"}]}
         })}
      end)

    hold
  end

  defp call(method, path, params) do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer agent-key")
    |> put_req_header("x-ontic-agent", "coordinator")
    |> put_req_header("x-ontic-session", "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11")
    |> dispatch(OnticWeb.AgentEndpoint, method, "/peer/v1/agent" <> path, params)
  end

  defp threads(params \\ %{}) do
    answer = call(:get, "/threads", params)
    refute answer.resp_body =~ ~r/quillfeather/i
    json_response(answer, 200)["threads"]
  end

  defp refusal(method, path, params), do: json_response(call(method, path, params), 422)["error"]

  defp deliver(to, more \\ %{}) do
    message = %{
      "message_id" => "msg-" <> Ecto.UUID.generate(version: 7),
      "to" => to,
      "text" => "It is ready.",
      "via" => "messages.send",
      "sender_session_id" => "6f1c1f0e-8a52-4b38-9d1a-0c2f1f7d9a11",
      "sender_name" => "Coordinator"
    }

    call(:post, "/messages/deliver", Map.merge(message, more))
  end

  @tag leak: 16
  test "status.threads lists the lead, the threads and the workers of the opened project", c do
    plan = thread!(c.opened, c.pm, "A plan")
    hidden = thread!(c.closed, c.clerk, "Quillfeather plan")
    session!(c.clerk, %{thread_id: hidden.id, project_id: c.closed.id, status: :running})
    ref = worker!(c.opened, "Trim the hedge", :running).ticket_ref
    worker!(c.closed, "Quillfeather import", :running)

    rows = Map.new(threads(%{"project" => "larkspur"}), &{&1["to"], &1})
    assert MapSet.new(Map.keys(rows)) == MapSet.new(["larkspur-pm", plan.id, ref])

    assert %{"title" => "A plan", "project" => "larkspur", "kind" => "project_thread"} =
             rows[plan.id]

    assert Map.keys(rows[ref]) ==
             ~w(kind last_active_at path project settled status title to)

    # A filter that finds nothing in what is shown says nothing of the rest.
    assert threads(%{"q" => "quill"}) == []
    assert [_ | _] = threads(%{"agent" => "larkspur-pm"})

    for {key, known, unknown} <- [
          {"project", "quillfeather", "no-such"},
          {"agent", "quillfeather-pm", "no-such"}
        ] do
      assert refusal(:get, "/threads", %{key => known}) ==
               String.replace(refusal(:get, "/threads", %{key => unknown}), unknown, known)
    end

    {:ok, _} = Projects.update_autonomy(:owner, c.opened, %{"linked_messages" => false})
    refute Enum.any?(threads(), &(&1["project"] == "larkspur"))
  end

  @tag spec: "ontic.access.req.one_domain_link"
  test "status.threads names a group only when all in it is of the link's domain", c do
    # A name of its own. Other files make Oakfield before Quillfeather, this one after it, and
    # two tests that take the same names in different orders deadlock in Postgres.
    slug = "oakfield-#{System.unique_integer([:positive])}"
    {:ok, work} = Projects.create(:owner, %{name: slug, slug: slug, domain: :work})
    pm = agent!(slug <> "-pm", work)

    [plan, past] =
      for title <- ["A plan", "A past"] do
        work
        |> thread!(pm, title)
        |> Ecto.Changeset.change(worktree_branch: nil)
        |> Repo.update!()
      end

    hidden = thread!(c.closed, c.clerk, "Quillfeather plan")
    {:ok, _} = Ontic.ThreadGroups.create("Harvest", [{:thread, plan.id}])
    both = [{:thread, past.id}, {:thread, hidden.id}]
    {:ok, _} = Ontic.ThreadGroups.create("Quillfeather move", both)

    rows = Map.new(threads(%{"project" => slug}), &{&1["to"], &1["group"]})
    assert {rows[plan.id], rows[past.id]} == {"Harvest", nil}
    assert is_map_key(rows, past.id)
  end

  test "a thread waits in status.threads only for a question that this link may see", c do
    plan = thread!(c.opened, c.pm, "A plan")
    asks = %{thread_id: plan.id, project_id: c.opened.id, status: :waiting}
    session = session!(c.pm, asks)
    worker = worker!(c.opened, "Trim the hedge", :waiting)
    status = fn -> Map.new(threads(), &{&1["to"], &1["status"]}) end

    hidden = [
      ask!(c.pm.id, session.id, c.closed),
      ask!(c.pm.id, worker.session_id, c.closed)
    ]

    assert %{"larkspur-pm" => "off"} = rows = status.()
    assert {rows[plan.id], rows[worker.ticket_ref]} == {"working", "working"}

    # Nor for one that the owner snoozed meanwhile.
    later = DateTime.add(DateTime.utc_now(), 1800)
    {:ok, 2} = Ontic.Holds.snooze(:owner, Enum.map(hidden, & &1.ref), later)
    rows = status.()
    assert {rows[plan.id], rows[worker.ticket_ref]} == {"working", "working"}

    ask!(c.pm.id, session.id, c.opened)
    ask!(c.pm.id, worker.session_id, c.opened)
    rows = status.()
    assert {rows[plan.id], rows[worker.ticket_ref]} == {"waiting", "waiting"}
  end

  test "workers.status says waiting only for a question that this link may see", c do
    worker = worker!(c.opened, "Trim the hedge", :waiting)

    state = fn ->
      answer = call(:get, "/workers/status", %{"ticket_ref" => worker.ticket_ref})
      [%{"state" => state}] = json_response(answer, 200)["workers"]
      state
    end

    ask!(c.pm.id, worker.session_id, c.closed)
    assert state.() == "running"

    ask!(c.pm.id, worker.session_id, c.opened)
    assert state.() == "waiting on you"
  end

  test "a link that gets all of the project hears how its worker runs, on the route and the line",
       c do
    ref = worker!(c.opened, "Trim the hedge", :running).ticket_ref

    entry = %{
      name: "annex",
      ssh_target: "me@annex",
      allowed_domains: ["work"],
      shared_projects: "full"
    }

    File.write!(Ontic.Instances.peers_path(), Jason.encode!([entry]))
    params = %{"ticket_ref" => ref}
    route = call(:get, "/workers/status", params) |> json_response(200)
    assert [%{"ticket" => ^ref, "harness" => _} = told] = route["workers"]
    assert [%{"ticket" => ^ref} = said] = over_line(params)["workers"]
    assert Map.keys(said) == Map.keys(told)

    route = call(:get, "/workers/read", params) |> json_response(200)
    assert %{"ticket" => ^ref} = route
    assert over_line(params, "worker-read") == route

    closed = worker!(c.closed, "Quillfeather import", :running).ticket_ref

    question = %{
      "kind" => "worker-read",
      "domain" => "work",
      "params" => %{"ticket_ref" => closed}
    }

    assert {422, body} = Ontic.Fleet.Line.answer("annex", question)
    assert Jason.decode!(body) == %{"error" => "#{closed} has no worker."}
  end

  defp over_line(params, kind \\ "worker-status") do
    question = %{"kind" => kind, "domain" => "work", "params" => params}
    assert {200, body} = Ontic.Fleet.Line.answer("annex", question)
    Jason.decode!(body)
  end

  @tag leak: 17
  test "workers.status says of an opened worker what it does and how it stands", c do
    ref = worker!(c.opened, "Trim the hedge", :running).ticket_ref
    closed = worker!(c.closed, "Quillfeather import", :running).ticket_ref

    for params <- [%{}, %{"ticket_ref" => ref}] do
      answer = call(:get, "/workers/status", params)
      refute answer.resp_body =~ ~r/quillfeather/i

      assert json_response(answer, 200)["workers"] == [
               %{
                 "ticket" => ref,
                 "title" => "Trim the hedge",
                 "project" => "larkspur",
                 "state" => "running"
               }
             ]

      # The same over the stream that the other machine holds open.
      assert over_line(params) == json_response(answer, 200)
    end

    assert over_line(%{"ticket_ref" => closed}) == %{"workers" => []}

    assert call(:get, "/workers/status", %{"ticket_ref" => closed}) |> json_response(200) ==
             %{"workers" => []}

    for {verb, act} <- [get: "read", post: "stop"] do
      assert refusal(verb, "/workers/#{act}", %{"ticket_ref" => ref}) == "#{ref} has no worker."
    end
  end

  test "the general agent sounds like nobody, also while it leads the opened project", c do
    plain = Agents.get(Threads.plain_slug())
    {:ok, _} = Projects.update(:owner, c.opened, %{lead_agent_id: plain.id})
    id = session!(plain, %{status: :idle}).id

    for to <- [plain.slug, plain.name, id],
        do: assert(json_response(deliver(to), 422)["error"] =~ "No agent or session goes by")
  end

  @tag leak: 12
  @tag leak: 13
  test "a closed one answers a message as nobody does, also when it ended or shares its name",
       c do
    agent!("quillfeather-two", c.closed, c.clerk.name)
    ended = worker!(c.closed, "Quillfeather import", :ended)
    live = worker!(c.closed, "Quillfeather export", :running)

    # One that was stopped before its first session.
    stopped =
      WorkersHelpers.insert_worker!(%{
        ticket_ref: "adhoc-" <> Ecto.UUID.generate(),
        title: "Quillfeather stop",
        project_id: c.closed.id,
        status: :started,
        mode: :prompt,
        repo: "home/quillfeather",
        stopped_at: DateTime.utc_now()
      })

    for to <- [
          "nobody-here",
          "quillfeather-pm",
          c.clerk.name,
          ended.ticket_ref,
          ended.session_id,
          stopped.ticket_ref,
          live.ticket_ref
        ],
        do:
          assert(json_response(deliver(to), 422)["error"] == "No agent or session goes by #{to}.")
  end

  @tag leak: 13
  test "an opened agent is reached by the name that a closed one has too", c do
    agent!("quillfeather-two", c.closed, "Gardener")
    gardener = agent!("larkspur-gardener", c.opened, "Gardener")
    assert %{"session_id" => id} = deliver("Gardener") |> json_response(200)
    assert Repo.get!(Ontic.Sessions.Session, id).agent_id == gardener.id
    assert [%Row{sender_instance: "annex"}] = Repo.all(from r in Row, where: r.session_id == ^id)
  end

  defp lead!(project, agent, title) do
    thread = thread!(project, agent, title)

    {:ok, _} =
      Projects.update(:owner, project, %{lead_agent_id: agent.id, lead_thread_id: thread.id})

    thread
  end

  defp reached(to),
    do: Repo.get!(Ontic.Sessions.Session, json_response(deliver(to), 200)["session_id"]).thread_id

  test "a lead is reached by its project and by its name, a closed one sounds like nobody", c do
    plain = Agents.get(Threads.plain_slug())
    lead = lead!(c.opened, plain, "Larkspur lead")
    lead!(c.closed, plain, "Quillfeather lead")

    for to <- ["larkspur", "LARKSPUR", "Larkspur lead", " larkspur LEAD"],
        do: assert(reached(to) == lead.id, to)

    for to <- ["quillfeather", "Quillfeather lead", "Quillfeather", "Quillfeather notes"],
        do:
          assert(json_response(deliver(to), 422)["error"] == "No agent or session goes by #{to}.")

    # Any other thread goes by its id alone.
    thread = thread!(c.opened, c.pm, "A plan")
    thread!(c.closed, c.clerk, "A plan")

    assert json_response(deliver("A plan"), 422)["error"] ==
             "No agent or session goes by A plan. Nearest: A plan (#{Ontic.Instances.name()}/#{thread.id})."

    {:ok, _} = Projects.update_autonomy(:owner, c.opened, %{"linked_messages" => false})

    for to <- ["larkspur", "Larkspur lead"],
        do:
          assert(json_response(deliver(to), 422)["error"] == "No agent or session goes by #{to}.")
  end

  test "a closed project is not named by the agent of the link's own domain that leads it", c do
    {:ok, work} =
      Projects.create(:owner, %{name: "Bramble", slug: "bramble", domain: :work})

    agent = agent!("bramble-pm", work)
    {:ok, _} = Projects.update(:owner, c.closed, %{lead_agent_id: agent.id})
    {:ok, _} = Projects.update(:owner, work, %{lead_agent_id: agent.id})

    assert json_response(deliver("quillfeather"), 422)["error"] ==
             "No agent or session goes by quillfeather."

    assert %{"session_id" => id} = json_response(deliver("bramble"), 200)
    assert Repo.get!(Ontic.Sessions.Session, id).agent_id == agent.id
  end

  test "a name that finds two is refused with the ids it may see, and no word of a closed one",
       c do
    lead = lead!(c.opened, c.pm, "The plan")
    lead!(c.closed, c.clerk, "The plan")
    assert reached("The plan") == lead.id

    twin = thread!(c.opened, c.pm, "the plan")
    error = json_response(deliver("The plan"), 422)["error"]
    assert error =~ "Several go by The plan: "
    assert error =~ lead.id and error =~ twin.id
    refute error =~ ~r/quillfeather/i

    agent!("larkspur-two", c.opened, "The plan")
    assert json_response(deliver("The plan"), 422)["error"] =~ "larkspur-two"
    assert reached("larkspur") == lead.id
  end

  test "a closed lead changes no answer about a thread of the link's own domain", c do
    {:ok, work} = Projects.create(:owner, %{name: "Bramble", slug: "bramble", domain: :work})
    agent = agent!("bramble-pm", work)
    for title <- ["quillfeather", "Quillfeather lead"], do: thread!(work, agent, title)

    ask = fn ->
      for to <- ["quillfeather", "Quillfeather lead"],
          do: json_response(deliver(to), 422)["error"]
    end

    before = ask.()
    assert Enum.all?(before, &(&1 =~ "No agent or session goes by"))
    lead!(c.closed, c.clerk, "Quillfeather lead")
    assert ask.() == before
  end

  test "a thread of a work project does not name the agent of a closed one that runs it", c do
    {:ok, work} = Projects.create(:owner, %{name: "Bramble", slug: "bramble", domain: :work})
    pm = agent!("bramble-pm", work)
    says = fn answer -> refute answer.resp_body =~ ~r/quillfeather-pm/i end

    lead!(work, c.clerk, "Bed plan")
    thread!(work, pm, "Bed plan")
    several = deliver("Bed plan")
    assert json_response(several, 422)["error"] =~ "(PM of bramble); "
    assert several.resp_body =~ "(in bramble)"
    says.(several)

    # With no title it goes by its project.
    lead = lead!(work, c.clerk, nil)
    reached = deliver("bramble")
    assert json_response(reached, 200)["target_name"] == "Bramble"
    says.(reached)

    listed = call(:get, "/threads", %{"project" => "bramble"})
    row = Enum.find(json_response(listed, 200)["threads"], &(&1["to"] == lead.id))
    assert %{"title" => "bramble", "lead" => true} = row
    says.(listed)

    entry = %{
      name: "annex",
      ssh_target: "me@annex",
      allowed_domains: ["work"],
      may_ask_here: false
    }

    File.write!(Ontic.Instances.peers_path(), Jason.encode!([entry]))
    refused = call(:get, "/threads", %{})
    assert json_response(refused, 422)["error"] =~ "/#{lead.id} (Bramble, bramble)"
    says.(refused)
  end

  test "a machine that may not read the threads hears which leads it may write to", c do
    path = Ontic.Instances.peers_path()

    peer = fn more ->
      entry = %{name: "annex", ssh_target: "me@annex", allowed_domains: ["work"]}
      File.write!(path, Jason.encode!([Map.merge(entry, more)]))
      File.chmod!(path, 0o600)
    end

    lead = lead!(c.opened, c.pm, "Larkspur lead")
    lead!(c.closed, c.clerk, "Quillfeather lead")
    peer.(%{may_ask_here: false})
    error = refusal(:get, "/threads", %{})
    assert error =~ "does not let annex read threads and memory there."
    assert error =~ "/#{lead.id} (Larkspur lead, larkspur)"
    refute error =~ ~r/quillfeather/i
    refute refusal(:get, "/sessions/#{Ecto.UUID.generate()}", %{}) =~ "leads"

    peer.(%{may_ask_here: false, may_write_here: false})
    refute refusal(:get, "/threads", %{}) =~ "leads"

    # The flag that counts is that of the route the router picks.
    peer.(%{may_start_here: true, may_write_here: false})
    plain = refusal(:post, "/messages/deliver", %{})
    assert plain =~ "does not let annex"
    assert refusal(:post, "/messages/%64eliver", %{}) == plain
  end

  test "a file for a personal project is refused, and nothing of it stays on disk", c do
    bytes = "a line of a log"
    sha256 = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

    for {to, said} <- [
          {"larkspur-pm", "larkspur-pm takes no files over this link. Send text only."},
          {"quillfeather-pm", "No agent or session goes by quillfeather-pm."}
        ] do
      id = "msg-" <> Ecto.UUID.generate(version: 7)
      file = %{"sha256" => sha256, "bytes" => byte_size(bytes)}

      piece =
        Map.merge(file, %{"message_id" => id, "offset" => 0, "data" => Base.encode64(bytes)})

      assert %{"have" => 15} = call(:post, "/messages/file", piece) |> json_response(200)
      files = [Map.put(file, "name", "a.log")]
      answer = deliver(to, %{"message_id" => id, "files" => files})
      assert json_response(answer, 422)["error"] == said
      refute File.exists?(Path.join([Paths.state_dir(), "message_files/from/annex", id]))
    end

    assert Path.wildcard(Path.join(Paths.state_dir(), "attachments/**/*.log")) == []
    assert Repo.all(Row) == []
    assert %{"session_id" => _} = deliver(c.pm.slug) |> json_response(200)
  end

  defmodule Boards do
    # A bw that answers with a ticket of the board's name.
    @behaviour Ontic.Bw

    @impl Ontic.Bw
    def run(["-C", path, act | _args]) do
      ticket = %{"id" => Path.basename(path) <> "-1", "title" => "A ticket", "status" => "open"}
      {:ok, Jason.encode!(if(act in ~w(list history), do: [ticket], else: ticket))}
    end

    @impl Ontic.Bw
    def url(_path, _id), do: :bare
  end

  @tag spec: "ontic.tools.acts_elsewhere"
  test "tickets of the opened project are read and written at full, a closed one's never", c do
    dir = Ontic.TestTmp.dir!("shared-boards-of-agents")

    [beds, nibs, shed] =
      for name <- ~w(beds nibs shed), do: Ontic.TestTmp.board!(Path.join(dir, name))

    boards = for board <- [beds, nibs, shed], do: {board, :personal}
    Ontic.ToolsHelpers.put_env(Ontic.Bw, boards: boards, impl: Boards)

    for {project, board} <- [
          {c.opened, beds},
          {c.opened, shed},
          {c.closed, nibs},
          {c.closed, shed}
        ],
        do: {:ok, _link} = Projects.BoardLinks.link(project, board)

    tool = &call(:get, "/tools/" <> &1, &2)

    create = fn board ->
      args = %{"board" => board, "title" => "Trim the hedge"}
      params = %{"request" => Ecto.UUID.generate(), "args" => args}
      call(:post, "/tools/bw.create", params)
    end

    link!(%{shared_projects: "full", may_start_here: true})
    assert %{"boards" => [^beds]} = json_response(tool.("bw.list", %{}), 200)
    assert %{"tickets" => [_one]} = json_response(tool.("bw.list", %{"board" => beds}), 200)
    show = &tool.("bw.show", %{"board" => &1, "id" => &2})
    assert %{"ticket" => %{"id" => "beds-1"}} = json_response(show.(beds, "beds-1"), 200)
    assert %{"ticket" => %{"id" => "beds-1"}} = json_response(create.(beds), 200)

    for closed <- [nibs, shed] do
      none = json_response(show.("no-such", "a-1"), 422)["error"]
      said = json_response(show.(closed, "a-1"), 422)["error"]
      assert said == String.replace(none, "no-such", closed)
      assert create.(closed).status == 422
    end

    link!(%{shared_projects: "files", may_start_here: true})
    assert %{"boards" => []} = json_response(tool.("bw.list", %{}), 200)
    assert show.(beds, "beds-1").status == 422
    assert create.(beds).status == 422
  end

  defp link!(more) do
    entry = Map.merge(%{name: "annex", ssh_target: "me@annex", allowed_domains: ["work"]}, more)
    File.write!(Ontic.Instances.peers_path(), Jason.encode!([entry]))
  end
end
