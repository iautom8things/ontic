Code.require_file("../workers/helpers.exs", __DIR__)

defmodule Ontic.Swarms.LinkedTest do
  # A swarm with a member on a linked machine (ontic.swarms.linked). Both ends run in one
  # database, so a test takes the message that one end wrote, clears that end's rows and
  # hands it to the other. This machine is homebox and the linked one annex, in turn.
  # async: false -- drives the global Workers.Server singleton
  use Ontic.RuntimeCase, async: false
  use Oban.Testing, repo: Ontic.Repo

  @moduletag :workers

  import Ontic.WorkersHelpers

  alias Ontic.{FakeHarness, FleetStub, Instances, Messages, Repo, Swarms, ToolsHelpers, Workers}
  alias Ontic.Fleet.{Line, Outbox, Store}
  alias Ontic.Jobs.{SwarmLinked, SwarmWake}
  alias Ontic.{Projects, Threads}
  alias Ontic.Sessions.Session
  alias Ontic.Swarms.{Linked, Member, Swarm, Wakes}
  alias Ontic.Threads.Away
  alias Ontic.Worktrees.Diff

  setup %{seeded: s} do
    FleetStub.use_stub!()
    put_env(Ontic.Instances.Config, name: "homebox")
    link!(%{})
    online!()
    boards!(%{"triage" => [project: "triage", tickets: ~w(bw-9k1 bw-7q2)]})
    %{session: pm} = caller!(s.pm)
    pm = pm |> Ecto.Changeset.change(status: :ended, end_reason: :finished) |> Repo.update!()
    {:ok, pm: caller(pm)}
  end

  defp link!(fields) do
    entry = %{"name" => "annex", "ssh_target" => "me@annex", "allowed_domains" => ["work"]}
    File.mkdir_p!(Path.dirname(Instances.peers_path()))
    File.write!(Instances.peers_path(), Jason.encode!([Map.merge(entry, fields)]))
    File.chmod!(Instances.peers_path(), 0o600)
  end

  defp online!(workers \\ []) do
    FleetStub.peer!("annex", %{
      status: :online,
      last_seen_at: DateTime.utc_now(),
      snapshot: %{"workers" => workers}
    })
  end

  defp caller(%Session{} = session) do
    ctx = ToolsHelpers.ctx(session)

    %{
      actor: ctx.actor,
      agent_id: ctx.agent.id,
      session_id: session.id,
      project: session.project_id && Repo.get(Ontic.Projects.Project, session.project_id)
    }
  end

  defp caller(ref), do: caller(Repo.get!(Session, worker!(ref).session_id))

  # Runs what waits for or came from the link, and answers what each said.
  defp work! do
    for job <- all_enqueued(worker: SwarmLinked) do
      answer = perform_job(SwarmLinked, job.args)
      if answer == :ok, do: job |> Ecto.Changeset.change(state: "completed") |> Repo.update!()
      answer
    end
  end

  defp wake! do
    for job <- all_enqueued(worker: SwarmWake) do
      answer = Wakes.deliver(job.args["mention_id"])
      Repo.delete!(job)
      answer
    end
  end

  # What went to annex, by what it does.
  defp sent do
    for row <- Repo.all(from o in Outbox, order_by: [asc: o.inserted_at]) do
      assert %{target_instance: "annex", via: "swarm", sender_domain: :work} = row
      row
    end
  end

  defp sent(act), do: Enum.filter(sent(), &(Jason.decode!(&1.body)["do"] == act))

  defp works, do: for(row <- sent("start"), do: Jason.decode!(row.body)["work"])

  defp hand!(row, fields \\ %{}) do
    Messages.receive_remote(
      Map.merge(
        %{
          instance: "annex",
          domain: :work,
          message_id: row.message_id,
          to: row.target_ref,
          text: row.body,
          via: row.via,
          sender_session_id: row.sender_session_id,
          sender_name: "swarm"
        },
        fields
      )
    )
  end

  # The newest stream of annex, which answers each question by what it asks.
  defp stream!(kinds, answers) do
    test = self()

    spawn_link(fn ->
      Process.put(:"$callers", [test])
      Line.open("annex", kinds)
      send(test, :streaming)
      answer_questions(test, answers)
    end)

    assert_receive :streaming
  end

  defp answer_questions(test, answers) do
    receive do
      {:line_question, text} ->
        question = Jason.decode!(text)
        send(test, {:asked, question})
        Line.take("annex", question["id"], 200, answers[question["params"]["ask"]])
        answer_questions(test, answers)
    end
  end

  # The board as annex reads it on the route.
  defp get(id, key, member) do
    :get
    |> Plug.Test.conn("/peer/v1/agent/swarms/#{id}?member=#{member}")
    |> Map.put(:host, "127.0.0.1")
    |> Plug.Conn.put_req_header("x-ontic-peer", "annex")
    |> Plug.Conn.put_req_header("authorization", "Bearer " <> key)
    |> OnticWeb.AgentEndpoint.call(OnticWeb.AgentEndpoint.init([]))
  end

  # The other machine has none of these rows.
  defp clear! do
    Repo.delete_all(Swarm)
    Repo.delete_all(Outbox)
    Repo.delete_all(Oban.Job)
  end

  # A swarm here whose member api annex was asked for.
  defp asked!(pm) do
    {:ok, %{swarm: id, members: [answer]}} =
      Swarms.start(pm, %{
        goal: "Ship the importer",
        members: [%{handle: "api", ticket_ref: "bw-9k1", machine: "annex"}]
      })

    assert %{handle: "api", status: "asked", machine: "annex", session_id: nil} = answer
    assert [:ok] = work!()
    id
  end

  # As annex sees it: the worker of the member runs here, and the board is there.
  defp member_here!(pm) do
    id = asked!(pm)
    [start] = sent("start")
    clear!()
    assert {:ok, %{delivery: "taken"}} = hand!(start)
    assert [:ok] = work!()
    follow_idle!(worker!("bw-9k1").session_id)
    id
  end

  defp prompts(log, ref) do
    id = worker!(ref).session_id
    for p <- FakeHarness.prompts(log), p["session"] == id, do: p["text"]
  end

  defp seat!(id) do
    from(m in Member, where: m.swarm_id == ^id and m.handle == "api")
    |> Repo.update_all(set: [target_id: "bw-9k1"])

    Repo.get_by!(Member, swarm_id: id, handle: "api")
  end

  @tag spec: "ontic.swarms.linked"
  test "a member's worker starts on its machine, knows the swarm and is seated at home", %{
    pm: pm,
    log: log
  } do
    id = member_here!(pm)

    assert [first] = prompts(log, "bw-9k1")
    assert first =~ "You are @api in a swarm"
    assert first =~ "The goal of the swarm: Ship the importer"
    assert %Swarm{home: "annex", status: :running, domain: :work} = Swarms.get(id)
    assert Swarms.handles(["bw-9k1"]) == %{"bw-9k1" => "api"}
    assert [:ok] = work!()
    assert [seated] = sent("seated")

    # The same message again starts no second worker.
    assert worker!("bw-9k1").start_ids == [Jason.decode!(seated.body)["member"]]

    # At home.
    clear!()
    home = asked!(pm)
    member = Repo.get_by!(Member, swarm_id: home, handle: "api")

    body =
      seated.body |> Jason.decode!() |> Map.merge(%{"swarm" => home, "member" => member.id})

    assert {:ok, _} = hand!(%{seated | body: Jason.encode!(body)})

    assert %{ref: "bw-9k1", machine: "annex"} =
             Enum.find(Swarms.members(home), &(&1.handle == "api"))

    # Its ref names a worker there, not one here.
    assert Swarms.handles(["bw-9k1"]) == %{}
  end

  @tag spec: "ontic.swarms.linked"
  test "a brief for a linked machine names the swarm's project, unless it names a place", %{
    pm: pm
  } do
    places = [%{}, %{repo: "acme/shop"}, %{project: "shop"}]

    members =
      for {place, n} <- Enum.with_index(places),
          do: Map.merge(%{handle: "m#{n}", task: "Look", machine: "annex"}, place)

    {:ok, _} = Swarms.start(pm, %{goal: "Ship", members: members})
    work!()

    assert Enum.sort_by(works(), & &1["project"]) |> Enum.map(&Map.take(&1, ["project", "repo"])) ==
             [%{"repo" => "acme/shop"}, %{"project" => "shop"}, %{"project" => pm.project.slug}]
  end

  @tag spec: "ontic.swarms.linked"
  test "a project that the link may not see is never named to the other machine", %{pm: pm} do
    # The link of annex serves work alone.
    member = &%{handle: &1, task: "Look", machine: "annex"}
    {:ok, %{swarm: id}} = Swarms.start(pm, %{goal: "Ship", members: [member.("one")]})
    work!()
    assert [%{"project" => slug}] = works()
    assert slug == pm.project.slug

    # The project is personal from now on, and the swarm began as work.
    {:ok, _} = Projects.update(:owner, pm.project, %{domain: :personal})

    swarm = Swarms.get(id)

    row =
      Repo.insert!(%Member{
        swarm_id: id,
        handle: "two",
        role: :author,
        target_type: :worker,
        peer: "annex"
      })

    :ok = Linked.start!(pm, swarm, [{row, member.("two")}])
    work!()
    assert [_one, two] = works()
    refute is_map_key(two, "project")

    # So annex refuses it as before.
    start = List.last(sent("start"))
    clear!()
    assert {:ok, _} = hand!(start)
    for _ <- 1..2, do: work!()
    assert [failed] = sent("failed")
    assert Jason.decode!(failed.body)["why"] =~ "Name a repo or a project"

    # A swarm of a personal project gets no member there at all.
    clear!()
    session = Repo.get!(Session, pm.session_id)

    assert {:error, "@three: The link to annex serves nothing personal."} =
             Swarms.start(caller(session), %{goal: "Ship", members: [member.("three")]})

    assert sent() == []
  end

  @tag spec: "ontic.swarms.linked"
  test "a worker that cannot start gives its name back, and the coordinator reads why", %{pm: pm} do
    id = asked!(pm)
    [start] = sent("start")
    clear!()
    body = start.body |> Jason.decode!() |> put_in(["work", "ticket_ref"], "bw-none")
    assert {:ok, _} = hand!(%{start | body: Jason.encode!(body)})
    assert [:ok] = work!()
    # Nobody of the swarm is here, so no row says that it runs. Home still hears of it.
    assert Swarms.get(id) == nil
    assert [:ok] = work!()
    assert [failed] = sent("failed")

    over = %{"do" => "end", "status" => "stopped", "swarm" => id}
    over = %{failed | message_id: "msg-over", body: Jason.encode!(over)}
    assert {:ok, _} = hand!(over)

    clear!()
    home = asked!(pm)
    member = Repo.get_by!(Member, swarm_id: home, handle: "api")
    body = failed.body |> Jason.decode!() |> Map.merge(%{"swarm" => home, "member" => member.id})
    assert {:ok, _} = hand!(%{failed | body: Jason.encode!(body)})
    assert [%{handle: "coordinator"}] = Swarms.members(home)
    assert [%{from: :ontic, text: "@api did not start on annex: " <> _}] = Swarms.posts(home)
    assert [_wake] = all_enqueued(worker: SwarmWake)
    refute id == home
  end

  @tag spec: "ontic.swarms.linked"
  test "a member that cannot start leaves the swarm to the others on its machine", %{pm: pm} do
    id = asked!(pm)
    [start] = sent("start")
    what = Jason.decode!(start.body)
    other = %{"id" => Ecto.UUID.generate(), "handle" => "web", "role" => "author"}

    clear!()
    assert {:ok, _} = hand!(start)

    web =
      %{what | "member" => other["id"], "roster" => [other | what["roster"]]}
      |> put_in(["work", "ticket_ref"], "bw-none")

    assert {:ok, _} = hand!(%{start | message_id: "msg-web", body: Jason.encode!(web)})
    for _ <- 1..2, do: work!()
    assert [%{body: body}] = sent("failed")
    assert Jason.decode!(body)["member"] == other["id"]
    assert %Swarm{status: :running} = Swarms.get(id)
    assert Repo.get_by!(Member, swarm_id: id, handle: "api").target_id == "bw-9k1"
    follow_idle!(worker!("bw-9k1").session_id)
  end

  @tag spec: "ontic.swarms.linked"
  test "a post there lands on the board here once, and a mention goes back with its round", %{
    pm: pm,
    log: log
  } do
    id = member_here!(pm)
    api = caller("bw-9k1")

    # A wake from home starts a turn, and its round goes with it.
    [member] = Repo.all(from m in Member, where: m.handle == "api")

    wake = %{
      message_id: "msg-swarm-#{Ecto.UUID.generate()}-3",
      target_ref: "swarm:" <> id,
      via: "swarm",
      sender_session_id: pm.session_id,
      body: Jason.encode!(%{do: "wake", swarm: id, member: member.id, text: "Which table?"})
    }

    assert {:ok, _} = hand!(wake)
    assert [:ok, :ok] = work!()
    assert eventually(fn -> length(prompts(log, "bw-9k1")) == 2 end)
    assert eventually(fn -> Repo.get!(Session, api.session_id).status == :idle end)
    assert List.last(prompts(log, "bw-9k1")) =~ "Which table?"

    # Handed over twice, it is read once.
    assert {:ok, _} = hand!(wake)
    assert work!() in [[], [:ok]]
    assert length(prompts(log, "bw-9k1")) == 2

    assert {:ok, %{post: nil, woke: [], note: "The board is on annex" <> _}} =
             Swarms.post(api, nil, "The table orders", ["coordinator"])

    assert [post] = sent("post")
    assert %{"depth" => 3, "text" => "The table orders"} = Jason.decode!(post.body)

    # At home.
    clear!()
    home = asked!(pm)
    member = seat!(home)
    body = post.body |> Jason.decode!() |> Map.merge(%{"swarm" => home, "member" => member.id})
    post = %{post | body: Jason.encode!(body)}
    assert {:ok, _} = hand!(post)
    assert {:ok, _} = hand!(post)

    assert [%{n: 1, from: "api", to: ["coordinator"], text: "The table orders"}] =
             Swarms.posts(home)

    assert [%{depth: 4}] = Repo.all(Ontic.Swarms.Mention)

    {:ok, %{woke: ["api"]}} = Swarms.post(pm, nil, "Good", ["api"])
    wake!()
    assert [back] = sent("wake")
    assert %{"text" => text, "owner" => false} = Jason.decode!(back.body)
    assert text =~ "@coordinator wrote post #2" and text =~ "Good"
    assert back.message_id =~ ~r/-1\z/
    assert byte_size(back.message_id) <= 64
  end

  @tag spec: "ontic.swarms.linked"
  test "only the member's own machine, in the swarm's domain, writes and reads", %{pm: pm} do
    id = asked!(pm)
    member = seat!(id)

    post = %{
      message_id: "msg-swarm-#{Ecto.UUID.generate()}-post",
      target_ref: "swarm:" <> id,
      via: "swarm",
      sender_session_id: pm.session_id,
      body:
        Jason.encode!(%{
          do: "post",
          swarm: id,
          id: Ecto.UUID.generate(),
          member: member.id,
          text: "Hi",
          handles: [],
          depth: 0
        })
    }

    assert {:error, "You are in no such swarm."} = hand!(post, %{instance: "nas"})
    assert {:error, "You are in no such swarm."} = hand!(post, %{domain: :personal})
    assert {:error, _} = hand!(post, %{text: "no json"})
    assert {:error, _} = hand!(post, %{text: Jason.encode!(%{do: "wipe", swarm: id})})

    lead = Repo.get_by!(Member, swarm_id: id, role: :coordinator)
    params = %{"id" => id, "member" => member.id}
    assert {:error, _} = Linked.board("nas", :work, params)
    assert {:error, _} = Linked.board("annex", :personal, params)
    assert {:error, _} = Linked.board("annex", :work, %{params | "member" => lead.id})
    assert Swarms.posts(id) == []

    # A name that nobody has: not written, and its author hears why.
    body = post.body |> Jason.decode!() |> Map.put("handles", ["nobody"])
    assert {:ok, _} = hand!(post, %{text: Jason.encode!(body)})
    assert [:ok] = work!()
    assert [note] = sent("wake")
    assert Jason.decode!(note.body)["text"] =~ "The swarm has no @nobody"

    assert {:ok, _} = hand!(post)
    assert {:ok, %{posts: [%{n: 1, text: "Hi"}]}} = Linked.board("annex", :work, params)
    # The read mark moved.
    assert {:ok, %{posts: []}} = Linked.board("annex", :work, params)
  end

  @tag spec: "ontic.swarms.linked"
  test "a member asks the board's machine over the connection that is there", %{pm: pm} do
    id = member_here!(pm)
    FleetStub.write_key!("annex", "work-key", :agent_work)
    test = self()

    Req.Test.stub(Ontic.Req, fn conn ->
      send(test, {:asked, conn.request_path, conn.query_string})
      Req.Test.json(conn, %{"swarm" => id, "posts" => []})
    end)

    assert {:ok, %{"swarm" => ^id}} = Swarms.read(caller("bw-9k1"), nil, after: 2)
    path = "/peer/v1/agent/swarms/" <> id
    assert_received {:asked, ^path, query}
    assert query =~ "after=2" and query =~ "member="

    link!(%{"enabled" => false})
    assert {:error, "The board is on annex: " <> why} = Swarms.read(caller("bw-9k1"), nil)
    assert why =~ "Go on with your own work."
  end

  @tag spec: "ontic.swarms.linked"
  test "the board's machine answers on its route and over an open stream alike", %{pm: pm} do
    id = asked!(pm)
    member = seat!(id)
    {:ok, _} = Swarms.post(pm, nil, "Begin with the table", ["api"])
    FleetStub.write_key!("annex", "work-key", :agent_work)

    assert %{status: 401} = get(id, "no-key", member.id)
    # The operator key alone opens no agent route.
    FleetStub.write_key!("annex", "operator-key")
    assert %{status: 403, resp_body: refused} = get(id, "operator-key", member.id)
    refute refused =~ "table"
    assert %{status: 422} = get(id, "work-key", Ecto.UUID.generate())
    assert %{status: 200, resp_body: body} = get(id, "work-key", member.id)
    assert %{"posts" => [%{"text" => "Begin with the table"}]} = Jason.decode!(body)

    {"swarm", params} =
      Line.question(:get, "/swarms/" <> id, %{"member" => member.id, "after" => 0})

    asked = %{"kind" => "swarm", "domain" => "work", "params" => params}
    assert {200, body} = Line.answer("annex", asked)
    assert %{"posts" => [%{"n" => 1}]} = Jason.decode!(body)
    assert {422, _} = Line.answer("annex", %{asked | "params" => %{"id" => id}})
  end

  @tag spec: "ontic.swarms.linked"
  test "a stop waits for a machine that sleeps and ends its workers when it comes", %{
    pm: pm,
    log: log
  } do
    home = asked!(pm)
    seat!(home)
    assert {:ok, %{status: :stopped, members: ["api"]}} = Swarms.stop(pm, nil)
    assert [:ok] = work!()
    assert [stop] = sent("end")
    clear!()

    id = member_here!(pm)
    body = stop.body |> Jason.decode!() |> Map.put("swarm", id)
    assert {:error, _} = hand!(%{stop | body: Jason.encode!(body)}, %{instance: "nas"})
    assert {:ok, _} = hand!(%{stop | body: Jason.encode!(body)})
    work!()
    assert %{status: :stopped} = Swarms.get(id)
    assert eventually(fn -> Workers.live_session("bw-9k1") == nil end)
    assert worker!("bw-9k1").stopped_at

    # What was on its way then wakes nobody.
    [member] = Repo.all(from m in Member, where: m.handle == "api")

    assert {:ok, _} =
             hand!(%{
               message_id: "msg-swarm-#{Ecto.UUID.generate()}-1",
               target_ref: "swarm:" <> id,
               via: "swarm",
               sender_session_id: pm.session_id,
               body: Jason.encode!(%{do: "wake", swarm: id, member: member.id, text: "Late"})
             })

    work!()
    assert Workers.live_session("bw-9k1") == nil
    assert length(prompts(log, "bw-9k1")) == 1
  end

  @tag spec: "ontic.swarms.delete"
  test "a deleted board goes on the member's machine too, after its worker was stopped", %{pm: pm} do
    home = asked!(pm)
    seat!(home)
    assert {:ok, %{status: :stopped}} = Swarms.stop(pm, nil)
    assert :ok = Swarms.delete(Workers.owner(), home)
    refute Swarms.get(home)
    assert [:ok, :ok] = work!()
    # The stop had not gone out yet, so the one message says both.
    assert [deleted] = sent("end")
    clear!()
    id = member_here!(pm)
    body = deleted.body |> Jason.decode!() |> Map.put("swarm", id)
    assert {:error, _} = hand!(%{deleted | body: Jason.encode!(body)}, %{instance: "nas"})
    assert {:ok, _} = hand!(%{deleted | body: Jason.encode!(body)})
    work!()
    refute Swarms.get(id)
    assert eventually(fn -> Workers.live_session("bw-9k1") == nil end)
    assert worker!("bw-9k1").stopped_at
  end

  @tag spec: "ontic.swarms.linked"
  test "a machine that knows no swarms, or not this domain, gets no member", %{pm: pm} do
    member = [%{handle: "api", ticket_ref: "bw-9k1", machine: "annex"}]
    start = fn -> Swarms.start(pm, %{goal: "Ship", members: member}) end

    FleetStub.older!("annex")
    assert {:error, "@api: annex runs an older Ontic" <> _} = start.()
    online!()
    link!(%{"allowed_domains" => ["personal"]})
    assert {:error, "@api: The link to annex serves nothing work."} = start.()
    link!(%{"may_write_here" => false})
    assert {:error, "@api: This machine takes no messages from annex" <> _} = start.()

    assert {:error, "@api: This machine has no peer named nas." <> _} =
             Swarms.start(pm, %{goal: "Ship", members: [%{hd(member) | machine: "nas"}]})

    assert Repo.aggregate(Swarm, :count) == 0
  end

  @tag spec: "ontic.swarms.linked"
  test "over a link for work alone nothing of a personal swarm goes across", %{pm: pm} do
    {:ok, project} =
      Projects.create(:owner, %{name: "Quill", slug: "quill", domain: :personal, repo_key: "o/q"})

    # The login is a work one. The project decides.
    session = Repo.get!(Session, pm.session_id)
    pm = session |> Ecto.Changeset.change(project_id: project.id) |> Repo.update!() |> caller()
    member = %{handle: "quill-api", ticket_ref: "bw-9k1", machine: "annex"}
    start = fn -> Swarms.start(pm, %{goal: "Ship quill", members: [member]}) end
    assert {:error, "@quill-api: The link to annex serves nothing personal."} = start.()

    # Begun while the link still served both.
    link!(%{"allowed_domains" => ["work", "personal"]})
    {:ok, %{swarm: id}} = start.()
    assert %{domain: :personal} = swarm = Swarms.get(id)
    member = Repo.get_by!(Member, swarm_id: id, handle: "quill-api")
    assert [:ok] = work!()
    assert [_start] = Outbox.pending_for("annex")

    picture = %{kind: :image, id: "x-1", name: "quill.png", mime: "image/png"}
    post = Ecto.UUID.generate()
    {:ok, _} = Swarms.write(swarm, member, "The quill table", [], 0, [picture], post)
    asked = %{"id" => id, "member" => member.id}
    assert {:ok, %{posts: [%{shows: [_picture]}]}} = Linked.board("annex", :personal, asked)

    # Then it serves work alone, and the other machine still holds a personal key.
    link!(%{})
    assert Outbox.pending_for("annex") == []
    rows = Repo.aggregate(Outbox, :count)

    # What waited is not sent again as a work message, as one to a person's agent would be.
    FleetStub.write_key!("annex", "work-key", :agent_work)
    FleetStub.write_key!("annex", "personal-key", :agent_personal)
    Req.Test.stub(Ontic.Req, fn _conn -> flunk("something went to annex") end)
    Outbox.push("annex")
    assert [%{status: :failed, sender_domain: :personal, body: nil}] = Repo.all(Outbox)

    Repo.update_all(from(m in Member, where: m.id == ^member.id), set: [target_id: "bw-9k1"])
    {:ok, _} = Swarms.post(pm, id, "Go on with quill", ["quill-api"])
    assert Enum.any?(wake!(), &match?({:error, _why}, &1))
    {:ok, _} = Swarms.stop(pm, id)
    assert [{:snooze, _}] = work!()
    assert Repo.aggregate(Outbox, :count) == rows
    Repo.update_all(Swarm, set: [status: :running])

    for {domain, key} <- [work: "work-key", personal: "personal-key"] do
      assert {:error, "You are in no such swarm."} = Linked.board("annex", domain, asked)
      question = %{"kind" => "swarm", "domain" => to_string(domain), "params" => asked}
      assert {422, body} = Line.answer("annex", question)
      assert %{status: 422, resp_body: read} = get(id, key, member.id)
      refute body =~ "quill" or read =~ "quill"

      # What that machine sends in, under either domain.
      text =
        Jason.encode!(%{
          do: "post",
          swarm: id,
          id: Ecto.UUID.generate(),
          member: member.id,
          text: "Hi",
          handles: []
        })

      message = %{
        message_id: "msg-1",
        target_ref: "swarm:" <> id,
        via: "swarm",
        sender_session_id: nil
      }

      assert {:error, why} = hand!(Map.put(message, :body, text), %{domain: domain})
      refute why =~ "quill"
    end

    assert length(Swarms.posts(id)) == 2

    # And a member here writes nothing to a board that is there.
    swarm = Repo.get!(Swarm, id) |> Ecto.Changeset.change(home: "annex") |> Repo.update!()

    assert {:error, "The link to annex serves nothing personal."} =
             Linked.post(swarm, member, "From quill", [], [], 0)

    assert Repo.aggregate(Outbox, :count) == rows
  end

  @tag spec: "ontic.swarms.linked"
  test "a personal login leads a swarm of a work project only after the owner's yes", %{pm: pm} do
    session = Repo.get!(Session, pm.session_id)
    session = session |> Ecto.Changeset.change(domain: :personal) |> Repo.update!()
    pm = caller(session)
    assert pm.project.domain == :work

    members = [%{handle: "api", ticket_ref: "bw-9k1", machine: "annex"}]
    start = fn -> Swarms.start(pm, %{goal: "Ship", members: members}) end
    assert {:error, "This project is work, so this crosses" <> _} = start.()
    assert Repo.aggregate(Swarm, :count) == 0

    :ok = Ontic.Domains.Crossing.agreed!(session)
    assert {:ok, %{swarm: id}} = start.()
    assert Swarms.get(id).domain == :work
  end

  @tag spec: "ontic.swarms.linked"
  test "a start that the other machine refuses does not keep the swarm busy", %{pm: pm} do
    id = asked!(pm)
    assert Wakes.look(id) == :busy
    [start] = sent("start")
    Outbox.failed!(start, "refused")
    assert Wakes.look(id) == :quiet
    assert [%{from: :ontic, text: text}] = Swarms.posts(id)
    assert text =~ "@api did not start or broke off"
  end

  @tag spec: "ontic.swarms.linked"
  test "a machine that only connects to this one gets a member and says what it does", %{pm: pm} do
    link!(%{"enabled" => false, "they_connect" => true, "ssh_target" => nil})
    long_ago = DateTime.add(DateTime.utc_now(), -1, :hour)

    FleetStub.peer!("annex", %{enabled: false, they_connect: true, last_seen_at: long_ago})
    |> Map.delete(:snapshot)
    |> Store.put()

    member = %{handle: "api", ticket_ref: "bw-9k1", machine: "annex"}
    start = fn -> Swarms.start(pm, %{goal: "Ship", members: [member]}) end
    assert {:error, "@api: This machine has not heard from annex yet." <> _} = start.()

    stream!(["threads"], %{})
    assert {:error, "@api: annex runs an older Ontic" <> _} = start.()

    stream!(["swarm"], %{"state" => %{"state" => "working"}})
    id = asked!(pm)
    member = seat!(id)

    Repo.update_all(Outbox,
      set: [status: :delivered, delivered_at: ~U[2026-01-01 00:00:00.000000Z]]
    )

    # It has no list of workers here, so its stream is asked each time.
    assert Wakes.look(id) == :busy
    assert_received {:asked, %{"kind" => "swarm", "domain" => "work", "params" => params}}
    assert params == %{"id" => id, "ask" => "state", "of" => member.id}

    stream!(["swarm"], %{"state" => %{"state" => "idle"}})
    assert Wakes.look(id) == :quiet
  end

  @tag spec: "ontic.swarms.linked"
  test "only the board's machine hears what a member here does", %{pm: pm} do
    id = member_here!(pm)
    member = Repo.get_by!(Member, swarm_id: id, handle: "api")
    params = %{"id" => id, "ask" => "state", "of" => member.id}
    assert {:ok, %{state: :idle}} = Linked.board("annex", :work, params)
    assert {:error, "You are in no such swarm."} = Linked.board("nas", :work, params)
    assert {:error, "You are in no such swarm."} = Linked.board("annex", :personal, params)
    other = %{params | "of" => Ecto.UUID.generate()}
    assert {:error, "You are in no such swarm."} = Linked.board("annex", :work, other)
  end

  # A coordinator in a thread, as one that can move is.
  defp in_thread!(s, id \\ Ecto.UUID.generate(version: 7)) do
    {:ok, thread} =
      Threads.create_standalone(%{agent: s.pm, title: "Ship the importer"}, by: :owner)

    Repo.update_all(from(t in Threads.Thread, where: t.id == ^thread.id), set: [id: id])
    thread = Threads.get(id)
    session = ToolsHelpers.session!(s.pm, thread_id: id, status: :ended, end_reason: :finished)
    {thread, caller(session)}
  end

  # What a move from annex leaves here: the swarms the thread led, and the machine of their board.
  defp came!(thread, swarms) do
    was = Repo.get_by!(Session, thread_id: thread.id)
    swarms = for {id, home} <- swarms, do: %{"id" => id, "home" => home}
    pointer = %{"from" => "annex", "swarms" => swarms}
    was |> Ecto.Changeset.change(pointer: pointer) |> Repo.update!()
  end

  defp goes!(thread, machine, there) do
    away = %{"move" => there, "state" => "moving", "instance" => machine, "at" => now()}
    thread = thread |> Ecto.Changeset.change(away: away) |> Repo.update!()
    {:ok, _gone} = Away.gone(thread, there, there)
  end

  defp now, do: DateTime.to_iso8601(DateTime.utc_now())

  defp from_annex!(act, id, fields) do
    body = Map.merge(%{do: act, swarm: id}, fields)

    message = %{
      message_id: "msg-swarm-#{Ecto.UUID.generate()}-#{act}",
      target_ref: "swarm:" <> id,
      via: "swarm"
    }

    hand!(Map.merge(message, %{sender_session_id: nil, body: Jason.encode!(body)}))
  end

  @tag spec: "ontic.swarms.follows"
  test "a swarm follows its coordinator's thread, and the board stays here", %{seeded: s} do
    {thread, lead} = in_thread!(s)
    id = asked!(lead)
    api = seat!(id)
    there = Ecto.UUID.generate(version: 7)
    goes!(thread, "annex", there)

    assert %{thread_id: ^there, machine: "annex"} = hd(Swarms.members(id))
    assert [:ok] = work!()
    assert [told] = sent("lead")
    assert %{"thread" => ^there, "goal" => "Ship the importer"} = Jason.decode!(told.body)
    # The old copy, which only the owner opens, is in no swarm.
    assert {:error, "You are in no running swarm." <> _} = Swarms.post(lead, nil, "Hello")

    # What names nobody goes to it there, with its round.
    {:ok, _} =
      from_annex!("post", id, %{
        id: Ecto.UUID.generate(),
        member: api.id,
        text: "Which table?",
        handles: [],
        depth: 2
      })

    assert [:ok] = wake!()
    assert [wake] = sent("wake")
    assert wake.message_id =~ ~r/-3\z/
    coordinator = Repo.get_by!(Member, swarm_id: id, role: :coordinator)
    assert %{"member" => member, "text" => text} = Jason.decode!(wake.body)
    assert member == coordinator.id and text =~ "Which table?"

    # It adds a member here, and hears of one that cannot start.
    add = fn member ->
      %{
        id: Ecto.UUID.generate(),
        member: coordinator.id,
        session: Ecto.UUID.generate(),
        members: [member]
      }
    end

    assert {:error, "You are in no such swarm."} =
             from_annex!("add", id, %{add.(%{}) | member: api.id})

    {:ok, _} =
      from_annex!("add", id, add.(%{handle: "ui", ticket_ref: "bw-7q2", machine: "homebox"}))

    {:ok, _} =
      from_annex!("add", id, add.(%{handle: "db", ticket_ref: "bw-none", machine: "homebox"}))

    assert [:ok, :ok] = work!()
    assert %{ref: "bw-7q2", machine: nil} = Enum.find(Swarms.members(id), &(&1.handle == "ui"))

    assert %{from: :ontic, text: "Nobody was added to the swarm. @db: " <> _} =
             List.last(Swarms.posts(id))

    follow_idle!(worker!("bw-7q2").session_id)

    # And only it ends the swarm.
    stop = %{status: "stopped", member: api.id}
    assert {:error, "You are in no such swarm."} = from_annex!("close", id, stop)
    {:ok, _} = from_annex!("close", id, %{stop | member: coordinator.id})
    assert Enum.all?(work!(), &(&1 == :ok))
    assert %{status: :stopped} = Swarms.get(id)
    assert worker!("bw-7q2").stopped_at
    assert [:ok] = work!()
    assert [_end] = sent("end")
  end

  @tag spec: "ontic.swarms.follows"
  test "a swarm stays when its coordinator goes where the link does not serve it", %{seeded: s} do
    {thread, lead} = in_thread!(s)
    id = asked!(lead)
    link!(%{"allowed_domains" => ["personal"]})
    goes!(thread, "annex", Ecto.UUID.generate(version: 7))
    assert %{thread_id: here, machine: nil} = hd(Swarms.members(id))
    assert here == thread.id
    assert work!() == []

    # And a thread of one domain leads no swarm of the other.
    link!(%{"allowed_domains" => ["work", "personal"]})
    clear!()
    member = Ecto.UUID.generate(version: 7)
    roster = [%{id: member, handle: "coordinator", role: "coordinator"}]
    told = %{do: "lead", swarm: id, goal: "G", member: member, thread: thread.id, roster: roster}
    message = %{message_id: "msg-1", target_ref: "swarm:" <> id, via: "swarm"}
    message = Map.merge(message, %{sender_session_id: nil, body: Jason.encode!(told)})
    assert {:error, "You are in no such swarm."} = hand!(message, %{domain: :personal})
    assert Swarms.get(id) == nil
  end

  @tag spec: "ontic.swarms.follows"
  test "a coordinator that came here leads the board there, until it goes on", %{seeded: s} do
    id = Ecto.UUID.generate(version: 7)
    member = Ecto.UUID.generate(version: 7)
    {thread, lead} = in_thread!(s)
    roster = [%{id: member, handle: "coordinator", role: "coordinator"}]
    told = %{goal: "Ship", member: member, thread: thread.id, roster: roster}

    assert {:error, "You are in no such swarm."} =
             from_annex!("lead", id, %{told | thread: Ecto.UUID.generate()})

    came!(thread, [{id, "annex"}])
    assert {:ok, _} = from_annex!("lead", id, told)
    assert %{home: "annex", status: :running} = Swarms.of_coordinator({:thread, thread.id})

    assert {:ok, %{state: :idle}} =
             Linked.board("annex", :work, %{"id" => id, "ask" => "state", "of" => member})

    assert {:error, "The board of this swarm is on annex. Open it there."} =
             Swarms.stop(Workers.owner(), id)

    ui = %{handle: "ui", ticket_ref: "bw-7q2", role: :author}

    assert {:ok, %{members: [%{status: "asked", machine: "homebox"}]}} =
             Swarms.add(lead, nil, [ui])

    assert {:ok, %{post: nil}} = Swarms.post(lead, nil, "Go", ["ui"])
    assert {:ok, %{status: :asked}} = Swarms.finish(lead, nil, "All in")
    assert [add] = sent("add")

    assert %{"members" => [%{"machine" => "homebox"}], "member" => ^member} =
             Jason.decode!(add.body)

    assert [_post] = sent("post")
    assert [close] = sent("close")
    assert %{"status" => "finished", "summary" => "All in"} = Jason.decode!(close.body)

    # On to a third machine. Home hears it, and a wake that was on its way still follows.
    there = Ecto.UUID.generate(version: 7)
    goes!(thread, "annex", there)
    assert [:ok] = work!()
    assert [moved] = sent("moved")
    assert %{"machine" => "annex", "thread" => ^there} = Jason.decode!(moved.body)
    assert {:error, "You are in no running swarm." <> _} = Swarms.post(lead, nil, "Hello")
    {:ok, _} = from_annex!("wake", id, %{member: member, text: "Late"})
    assert [:ok] = work!()
    late = Repo.one!(from o in Outbox, where: o.target_ref == ^there)

    # It is a message for that thread, and no message of the swarm's own.
    assert {:error, "No " <> _} = hand!(%{late | target_ref: Ecto.UUID.generate()})
  end

  @tag spec: "ontic.swarms.follows"
  test "a thread leads a swarm of another machine only when its move here named both", %{
    seeded: s
  } do
    {id, member} = {Ecto.UUID.generate(version: 7), Ecto.UUID.generate(version: 7)}
    {thread, _lead} = in_thread!(s)
    roster = [%{id: member, handle: "coordinator", role: "coordinator"}]
    told = %{goal: "Ship", member: member, thread: thread.id, roster: roster}

    for swarms <- [[], [{Ecto.UUID.generate(), "annex"}], [{id, "nas"}]] do
      came!(thread, swarms)
      assert {:error, "You are in no such swarm."} = from_annex!("lead", id, told)
      assert Swarms.get(id) == nil
    end

    # A move from an older Ontic names no swarms, only the machine the thread came from.
    was = Repo.get_by!(Session, thread_id: thread.id)
    was = was |> Ecto.Changeset.change(pointer: %{"from" => "nas"}) |> Repo.update!()
    assert {:error, "You are in no such swarm."} = from_annex!("lead", id, told)

    was |> Ecto.Changeset.change(pointer: %{"from" => "annex"}) |> Repo.update!()
    assert {:ok, _} = from_annex!("lead", id, told)
    assert %{home: "annex", status: :running} = Swarms.of_coordinator({:thread, thread.id})
  end

  @tag spec: "ontic.swarms.linked"
  test "a start brings no thread of this machine into a swarm", %{seeded: s, pm: pm} do
    id = asked!(pm)
    [start] = sent("start")
    what = Jason.decode!(start.body)
    {thread, _lead} = in_thread!(s)
    clear!()

    roster = for m <- what["roster"], do: Map.put(m, "thread", thread.id)
    named = %{start | body: Jason.encode!(%{what | "roster" => roster})}
    assert {:error, "You are in no such swarm."} = hand!(named)
    assert Swarms.get(id) == nil and work!() == []

    # Nor one that an earlier start named for another member.
    [lead] = for %{"role" => "coordinator"} = m <- what["roster"], do: m
    roster = for m <- what["roster"], do: if(m == lead, do: %{m | "thread" => thread.id}, else: m)
    assert {:ok, _} = hand!(%{start | body: Jason.encode!(%{what | "roster" => roster})})

    again = %{
      start
      | message_id: "msg-again",
        body: Jason.encode!(%{what | "member" => lead["id"]})
    }

    assert {:error, "You are in no such swarm."} = hand!(again)
    assert Repo.get!(Member, lead["id"]).peer == "annex"

    # And no wake for that member reaches the thread here.
    wake = %{member: lead["id"], text: "Go", owner: true}
    assert {:error, "You are in no such swarm."} = from_annex!("wake", id, wake)
  end

  @tag spec: "ontic.swarms.linked"
  test "the owner's post on a board elsewhere says which machine it comes from", %{
    pm: pm,
    log: log
  } do
    id = member_here!(pm)
    api = Repo.get_by!(Member, swarm_id: id, handle: "api")
    wake = %{member: api.id, text: "Keep the old format", owner: true}

    # Only for a member of that very swarm.
    other = Repo.insert!(%Swarm{goal: "Another", domain: :work})
    row = %Member{swarm_id: other.id, handle: "web", role: :author, target_type: :worker}
    web = Repo.insert!(%{row | target_id: "bw-7q2"})

    assert {:error, "You are in no such swarm."} =
             from_annex!("wake", id, %{wake | member: web.id})

    assert {:ok, _} = from_annex!("wake", id, wake)
    work!()
    assert eventually(fn -> length(prompts(log, "bw-9k1")) == 2 end)
    owner = Ontic.Identity.display_name()

    assert List.last(prompts(log, "bw-9k1")) =~
             "[Ontic: #{owner} on the swarm's board, as annex says]\n\nKeep the old format"
  end

  @tag spec: "ontic.swarms.follows"
  test "home hears where its coordinator went on, also back to itself", %{seeded: s} do
    {thread, lead} = in_thread!(s)
    id = asked!(lead)
    goes!(thread, "annex", Ecto.UUID.generate(version: 7))
    member = Repo.get_by!(Member, swarm_id: id, role: :coordinator)
    {_back, again} = in_thread!(s, there = Ecto.UUID.generate(version: 7))

    moved = %{member: member.id, machine: "homebox", thread: there}

    # A thread of the other domain, and one that is not here, lead no swarm of this one.
    {:ok, other} = Threads.create_standalone(%{harness: :claude, profile: "personal"}, by: :owner)
    assert Threads.domain(other) == :personal

    for thread <- [other.id, Ecto.UUID.generate()] do
      assert {:error, "You are in no such swarm."} =
               from_annex!("moved", id, %{moved | thread: thread})
    end

    assert {:error, "You are in no such swarm."} =
             from_annex!("moved", id, %{moved | member: Ecto.UUID.generate()})

    # The machine it left may call this one by another name.
    ids = %{"desk" => Instances.local!().id}
    FleetStub.peer!("annex", %{status: :online, snapshot: %{"machines" => ids}})
    assert {:ok, _} = from_annex!("moved", id, %{moved | machine: "desk"})
    assert %{peer: nil, target_id: ^there} = Repo.reload!(member)
    assert {:ok, %{post: 1}} = Swarms.post(again, nil, "Back")
    # The machine it left leads no more.
    assert {:error, "You are in no such swarm."} = from_annex!("moved", id, moved)
  end

  @tag spec: "ontic.swarms.reads"
  test "a handle is asked for by machine and ref, and a file there says where it is", %{pm: pm} do
    id = asked!(pm)
    seat!(id)
    there = {"annex", "bw-9k1"}
    assert Swarms.handles([there, {nil, "bw-9k1"}, {"nas", "bw-9k1"}]) == %{there => "api"}

    assert {:error, "This file is on annex, and annex does not answer now."} =
             Swarms.change_lines(id, "api", "lib/a.ex")
  end

  @tag spec: "ontic.swarms.linked"
  test "the changed files of a member there read as those of one here", %{pm: pm} do
    # On its own machine.
    there = member_here!(pm)
    member = Repo.get_by!(Member, swarm_id: there, handle: "api")

    put_env(Diff,
      impl: Diff.Stub,
      answers: %{
        worker!("bw-9k1").worktree => %{
          branch: [%{path: "lib/a.ex", added: 5, deleted: 1}, %{path: "logo.png", hold: :binary}],
          patches: %{"lib/a.ex" => "@@ -1,1 +1,1 @@\n-old\n+new"}
        }
      }
    )

    [mine] = Swarms.changes(there)
    {:ok, lines} = Swarms.change_lines(there, "api", "lib/a.ex")
    params = %{"id" => there, "of" => member.id, "path" => "lib/a.ex"}

    answers =
      for ask <- ["changes", "lines"], into: %{} do
        {:ok, answer} = Linked.board("annex", :work, Map.put(params, "ask", ask))
        {ask, answer |> Jason.encode!() |> Jason.decode!()}
      end

    held = %{params | "path" => "logo.png"}
    assert {:ok, %{hold: :binary}} = Linked.board("annex", :work, Map.put(held, "ask", "lines"))
    assert {:error, _} = Linked.board("nas", :work, Map.put(params, "ask", "changes"))
    assert {:error, _} = Linked.board("annex", :work, Map.put(params, "ask", "secrets"))

    # At home.
    clear!()
    id = asked!(pm)
    seat!(id)
    assert Swarms.changes(id) == [%{handle: "api", unread: "annex"}]
    link!(%{"enabled" => false, "they_connect" => true, "ssh_target" => nil})
    stream!(["swarm"], answers)
    assert Swarms.changes(id) == [mine]
    assert Swarms.change_lines(id, "api", "lib/a.ex") == {:ok, lines}

    stream!(["swarm"], %{
      "lines" => %{"hold" => "binary"},
      "changes" => %{
        "change" => %{"branch" => "b", "files" => [%{"path" => "a", "status" => "odd"}]}
      }
    })

    assert Swarms.change_lines(id, "api", "logo.png") == {:error, :binary}
    assert [%{files: []}] = Swarms.changes(id)

    # One that answers and changed nothing is no machine out of reach.
    stream!(["swarm"], %{"changes" => %{"change" => nil}})
    assert Swarms.changes(id) == []
  end

  @tag spec: "ontic.swarms.quiet"
  test "quiet reads what the machine last said, and names one that is silent", %{pm: pm} do
    id = asked!(pm)
    assert Wakes.look(id) == :busy
    seat!(id)

    Repo.update_all(Outbox,
      set: [status: :delivered, delivered_at: ~U[2026-01-01 00:00:00.000000Z]]
    )

    online!([%{"ref" => "bw-9k1", "state" => "running", "title" => "Tables"}])

    assert Wakes.look(id) == :busy
    assert %{title: "Tables"} = Enum.find(Swarms.members(id), &(&1.handle == "api"))

    :ok =
      Store.put(%{
        FleetStub.peer!("annex")
        | status: :offline,
          last_seen_at: DateTime.add(DateTime.utc_now(), -1, :hour)
      })

    assert Wakes.look(id) == :quiet
    assert [%{from: :ontic, text: text}] = Swarms.posts(id)
    assert text =~ "@api on annex cannot be reached now"
  end

  @tag spec: "ontic.swarms.quiet"
  test "a member there that waits for the owner is told as one here", %{pm: pm} do
    id = asked!(pm)
    seat!(id)

    Repo.update_all(Outbox,
      set: [status: :delivered, delivered_at: ~U[2026-01-01 00:00:00.000000Z]]
    )

    online!([%{"ref" => "bw-9k1", "state" => "waiting", "title" => "Tables"}])

    assert Wakes.look(id) == :busy
    assert [%{text: "The swarm stands still: @api waits for " <> _}] = Swarms.posts(id)
    assert [:ok] = wake!()
  end

  describe "a coordinator that asks first" do
    @describetag spec: ["ontic.swarms.linked", "ontic.workers.keeps_ask"]

    defp switch!(on?), do: :ok = Ontic.Safety.Switches.switch(:owner, :ask_first, on?)

    defp knows_ask!(number \\ 27) do
      snapshot = %{"workers" => [], "protocol_version" => number}
      FleetStub.peer!("annex", %{status: :online, snapshot: snapshot})
    end

    defp asks!(caller) do
      Session
      |> Repo.get!(caller.session_id)
      |> Ecto.Changeset.change(mode: :ask)
      |> Repo.update!()

      caller
    end

    defp said(act), do: for(row <- sent(act), do: Jason.decode!(row.body)["ask"])

    test "gets a member only where the word is kept, by its snapshot or its stream", %{pm: pm} do
      switch!(false)
      member = %{handle: "api", ticket_ref: "bw-9k1", machine: "annex"}
      start = fn -> Swarms.start(asks!(pm), %{goal: "Ship", members: [member]}) end
      knows_ask!(26)
      assert {:error, "@api: You ask first" <> _} = start.()

      # It answers for swarms over its stream, and that says nothing of the word.
      Store.update("annex", &%{&1 | snapshot: nil})
      stream!(Line.kinds(), %{})
      assert {:error, "@api: You ask first" <> _} = start.()
      assert Repo.all(Swarm) == [] and sent() == []

      knows_ask!()
      # The newest stream says what that machine is now.
      assert {:error, "@api: You ask first" <> _} = start.()
    end

    test "has its word kept by the worker there, whose machine lets agents start free ones", %{
      pm: pm
    } do
      assert Ontic.Agents.current_version(Ontic.Agents.get("worker")).permission == :run_free
      switch!(false)
      knows_ask!()
      id = pm |> asks!() |> asked!()
      assert said("start") == [true]
      [start] = sent("start")

      # As annex sees it, with its own switch on.
      clear!()
      switch!(true)
      assert {:ok, _} = hand!(start)
      assert [:ok] = work!()
      assert %Swarm{home: "annex"} = Swarms.get(id)
      assert worker!("bw-9k1").permission == :ask
      assert Repo.get!(Session, worker!("bw-9k1").session_id).mode == :ask
    end

    test "that leads from a linked machine has its word passed on, here and to a third one", %{
      seeded: s
    } do
      {thread, lead} = in_thread!(s)
      knows_ask!()
      id = asked!(lead)
      seat!(id)
      goes!(thread, "annex", Ecto.UUID.generate(version: 7))
      assert [:ok] = work!()
      assert said("start") == [false]
      coordinator = Repo.get_by!(Member, swarm_id: id, role: :coordinator)

      add = fn member ->
        from_annex!("add", id, %{
          id: Ecto.UUID.generate(),
          member: coordinator.id,
          session: Ecto.UUID.generate(),
          ask: true,
          members: [member]
        })
      end

      # The switch of this machine is on, and the word still counts.
      assert Ontic.Safety.AskFirst.starts_free?()
      {:ok, _} = add.(%{handle: "ui", ticket_ref: "bw-7q2", machine: "homebox"})
      {:ok, _} = add.(%{handle: "db", task: "Look", machine: "annex"})
      assert [:ok, :ok] = work!()
      assert worker!("bw-7q2").permission == :ask
      assert Enum.all?(work!(), &(&1 == :ok))
      assert said("start") == [false, true]
      follow_idle!(worker!("bw-7q2").session_id)

      # A third machine that cannot keep it gets nobody.
      knows_ask!(26)
      {:ok, _} = add.(%{handle: "io", task: "Look", machine: "annex"})
      assert [:ok] = work!()

      assert %{text: "Nobody was added to the swarm. @io: You ask first" <> _} =
               List.last(Swarms.posts(id))
    end

    test "says it with the members it adds to a board elsewhere", %{seeded: s} do
      id = Ecto.UUID.generate(version: 7)
      member = Ecto.UUID.generate(version: 7)
      {thread, lead} = in_thread!(s)
      roster = [%{id: member, handle: "coordinator", role: "coordinator"}]
      came!(thread, [{id, "annex"}])
      told = %{goal: "Ship", member: member, thread: thread.id, roster: roster}
      assert {:ok, _} = from_annex!("lead", id, told)

      switch!(false)
      knows_ask!(26)
      add = fn -> Swarms.add(asks!(lead), nil, [%{handle: "ui", ticket_ref: "bw-7q2"}]) end
      assert {:error, "You ask first" <> _} = add.()
      assert sent("add") == []
      knows_ask!()
      assert {:ok, _} = add.()
      assert said("add") == [true]
    end
  end
end
