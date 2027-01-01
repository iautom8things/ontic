defmodule OnticWeb.Peer.ArtifactsControllerTest do
  # What a linked machine reads of the artifacts here. Every login in it is for work, since a
  # thing is its project's before it is its login's, so a domain check on the node alone fails.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_platform
  @moduletag spec: "ontic.artifacts.linked_library"

  import Ontic.ToolsHelpers, only: [session!: 2]

  alias Ontic.{Agents, FleetStub, Instances, Ontology, Projects, Repo, Threads, ToolsHelpers}
  alias Ontic.Artifacts.{Membership, Thumbs}
  alias OnticWeb.LinkedArtifacts
  alias OnticWeb.Peer.{ArtifactsController, Scope}

  @png Base.decode64!(
         "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg=="
       )

  defmodule Stored do
    # The call's id is the session's, so a row tells which session showed it.
    def history(%{"id" => id}) do
      tool = %{
        call_id: id,
        name: "mcp__ontic__thread_show_part",
        input: %{"kind" => "html", "spec" => %{"title" => id, "html" => "<p>#{id}</p>"}},
        output: Jason.encode!(%{part_ref: "p-" <> String.pad_trailing(id, 16, "a")})
      }

      at = DateTime.to_iso8601(DateTime.utc_now())
      {:ok, [%{role: :assistant, message_id: "m-1", text: "", at: at, tools: [tool]}]}
    end
  end

  setup do
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
    FleetStub.use_stub!()
    for scope <- [:operator, :agent_work], do: FleetStub.write_key!("annex", "#{scope}", scope)
    link!(["work"])
    {:ok, work: world!("Oakfield", :work), personal: world!("Quillfeather", :personal)}
  end

  defp link!(domains, shares \\ "messages") do
    path = Instances.peers_path()
    File.mkdir_p!(Path.dirname(path))

    entry = %{
      name: "annex",
      ssh_target: "me@annex",
      allowed_domains: domains,
      shared_projects: shares
    }

    File.write!(path, Jason.encode!([entry]))
    File.chmod!(path, 0o600)
  end

  defp world!(name, domain) do
    slug = String.downcase(name)
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: domain})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: name <> " PM",
        kind: :chat,
        project_id: project.id,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    {:ok, thread} = Threads.create(project, %{title: name <> " plan"}, by: :owner)
    session = session!(agent, %{domain: :work, thread_id: thread.id, project_id: project.id})
    %{project: project, agent: agent, thread: thread, session: session}
  end

  defp node!(name, sessions, attrs \\ %{}) do
    n = System.unique_integer([:positive])

    props =
      Map.merge(
        %{
          "provider" => "field_note",
          "content_type" => "markdown",
          "path" => "/gone/#{n}.md",
          "last_published_at" => DateTime.to_iso8601(DateTime.utc_now())
        },
        Map.get(attrs, :props, %{})
      )

    attrs = attrs |> Map.put(:props, props) |> Map.merge(%{kind: "artifact", name: name})
    {:ok, node} = Ontology.create_node({:system, :test}, Map.put_new(attrs, :domain, :work))
    for session <- sessions, do: Membership.record(node, session, 1)
    node
  end

  defp call(path, params \\ %{}, key \\ "operator", under \\ "/peer/v1/artifacts") do
    build_conn()
    |> put_req_header("x-ontic-peer", "annex")
    |> put_req_header("authorization", "Bearer #{key}")
    |> dispatch(OnticWeb.AgentEndpoint, :get, under <> path, params)
  end

  defp of_thread(slug, rest \\ "", params \\ %{}),
    do: call("/operator/threads/#{slug}/artifacts#{rest}", params, "operator", "/peer/v1")

  defp list(params \\ %{}), do: call("", params) |> json_response(200)
  defp names(params \\ %{}), do: for(%{"name" => name} <- list(params)["rows"], do: name)

  test "a link for one domain lists what that domain's sessions and projects made alone", c do
    work = node!("Work report", [c.work.session], %{project_id: c.work.project.id})
    hidden = node!("Diary one", [c.personal.session])
    owned = node!("Diary two", [], %{project_id: c.personal.project.id, domain: :personal})
    # Made in both, so it is the stricter one's.
    both = node!("Diary three", [c.work.session, c.personal.session])
    helper = %{kind: :helper, domain: :work, project_id: nil}

    helped =
      session!(c.personal.agent, Map.put(helper, :parent_session_id, c.personal.session.id))

    asked = node!("Diary four", [helped])
    own = session!(Agents.get("chief-of-staff"), %{domain: :work, project_id: nil})
    chief = node!("Diary five", [own])
    unknown = node!("Diary six", [])

    named =
      node!("Diary seven", [c.work.session], %{props: %{"session_id" => c.personal.session.id}})

    assert %{"rows" => [row], "next" => nil} = answer = list()
    assert row["key"] == "n-" <> work.id
    assert row["domain"] == "work"
    path = "/chat/" <> c.work.thread.id
    assert %{"path" => ^path, "name" => "Oakfield plan", "mark" => mark} = row["thread"]
    assert %{"shape" => _, "hue" => _} = mark
    assert Map.keys(row["thread"]) == ~w(harness mark name path session_id turn_seq)
    assert row["thread"]["session_id"] == c.work.session.id
    assert row["thread"]["turn_seq"] == 1
    refute answer |> Jason.encode!() |> String.downcase() =~ ~r/quillfeather|diary/
    assert Map.keys(answer) == ["next", "rows"]

    # The same rule under each key, for the image too, and no answer tells the two apart.
    gone = call("/n-" <> Ecto.UUID.generate())
    assert gone.status == 404

    for node <- [hidden, owned, both, asked, chief, unknown, named],
        rest <- ["", "/image", "/thumb"] do
      refused = call("/n-#{node.id}#{rest}")
      assert {refused.status, refused.resp_body} == {404, gone.resp_body}, node.name <> rest
    end

    assert %{"row" => %{"name" => "Work report"}, "failed" => _} =
             call("/n-" <> work.id) |> json_response(200)

    # Asking for the other domain gets nothing more.
    assert names(%{"domain" => "personal"}) == []
    assert call("/n-" <> hidden.id, %{"domain" => "personal"}).status == 404

    link!(["work", "personal"])
    assert length(names()) == 8
    assert call("/n-" <> hidden.id).status == 200
  end

  @tag spec: "ontic.artifacts.scopes"
  test "a work link sees no page a work login made in a personal project, in any thread", c do
    home = c.personal.project.id
    page = &node!("Diary", &1, %{project_id: home, domain: :personal})
    own = page.([c.personal.session])

    # A thread that moved from the personal project to the work one, and an agent of no project.
    moved =
      session!(c.work.agent, %{domain: :work, thread_id: c.work.thread.id, project_id: home})

    Membership.record(own, moved, 1)

    {:ok, %{agent: loose}} =
      Agents.create(:owner, %{
        slug: "loose",
        name: "Loose",
        kind: :chat,
        harness: :claude,
        model: "opus",
        profile: "work",
        permission: :ask
      })

    for agent <- [loose, Agents.get("plain")] do
      Membership.record(own, session!(agent, %{domain: :work, project_id: home}), 1)
      session!(agent, %{domain: :work, project_id: nil})
    end

    node!("Work report", [c.work.session], %{project_id: c.work.project.id})
    rows = &for(%{"name" => name} <- json_response(of_thread(&1), 200)["rows"], do: name)

    for slug <- [c.personal.thread.id, "plain"], do: assert(of_thread(slug).status == 403)
    assert rows.(c.work.thread.id) == ["Work report"]
    assert rows.("loose") == []

    for slug <- [c.work.thread.id, "loose"],
        rest <- ["", "/image"],
        do: assert(of_thread(slug, "/n-#{own.id}#{rest}").status == 404)

    assert names() == ["Work report"]

    for {key, asked} <- [{"q", "diary"}, {"agent", "loose"}, {"project", "quillfeather"}],
        do: assert(names(%{key => asked}) == [])

    link!(["work", "personal"])
    assert rows.(c.personal.thread.id) == ["Diary"]
    assert Enum.sort(rows.(c.work.thread.id)) == ["Diary", "Work report"]
    for slug <- ["loose", "plain"], do: assert(rows.(slug) == ["Diary"])
  end

  @tag spec: "ontic.artifacts.scopes"
  test "a work link sees no widget an older session showed in a personal project", c do
    Ontic.TestEnv.put(Ontic.Harness, modules: %{claude: Stored})
    plan = %{domain: :work, thread_id: c.work.thread.id}

    for {title, project} <- [{"report", c.work.project.id}, {"diary", c.personal.project.id}],
        do:
          session!(
            c.work.agent,
            Map.merge(plan, %{project_id: project, pointer: %{"id" => title}})
          )

    older = fn ->
      rows = json_response(of_thread(c.work.thread.id, "", %{"older" => "1"}), 200)["rows"]
      rows |> Enum.map(& &1["name"]) |> Enum.sort()
    end

    assert older.() == ["report"]
    assert of_thread(c.work.thread.id, "/p-report").status == 200
    assert of_thread(c.work.thread.id, "/p-diary").status == 404

    link!(["work", "personal"])
    assert older.() == ["diary", "report"]
  end

  test "the rule itself: one maker of the other domain is enough to leave an artifact out", c do
    ours = node!("Work report", [c.work.session])
    both = node!("Diary", [c.work.session, c.personal.session])
    assert Scope.artifacts([ours, both], :work) == [ours]
    assert Scope.artifacts([ours, both], :personal) == []

    assert %{"rows" => [%{key: key}]} = LinkedArtifacts.page_json(%{}, [:work])
    assert key == "n-" <> ours.id
    assert LinkedArtifacts.item_json("n-" <> both.id, %{}, [:work]) == nil

    conn = Plug.Conn.assign(build_conn(), :peer_domains, [:work])
    assert %{"rows" => [_]} = conn |> ArtifactsController.index(%{}) |> json_response(200)
    assert conn |> ArtifactsController.show(%{"key" => "n-" <> both.id}) |> response(404)
  end

  @tag spec: "ontic.artifacts.versions"
  test "a version made in the other domain too leaves the older one here, with no count", c do
    made = &%{props: %{"title" => &1, "session_id" => c.work.session.id}}
    old = node!("Plan", [c.work.session], made.("Plan"))
    next = node!("Plan (corrected)", [c.work.session], made.("Plan (corrected)"))

    assert [%{"name" => "Plan (corrected)", "versions" => [_, %{"key" => key}]}] = list()["rows"]
    assert key == "n-" <> old.id
    assert %{"row" => %{"name" => "Plan"}} = call("/" <> key) |> json_response(200)

    Membership.record(next, c.personal.session, 1)
    assert [%{"name" => "Plan"} = row] = list()["rows"]
    refute is_map_key(row, "versions")
  end

  @tag spec: "ontic.artifacts.versions"
  test "a correction whose own page is hidden joins the one before it, among what shows", c do
    props = &%{"title" => &1, "session_id" => c.work.session.id}
    made = &node!(&1, [c.work.session], %{props: props.(&2)})
    [a, b, last] = [made.("A", "Plan"), made.("B", "Plan"), made.("C", "Plan (corrected)")]

    assert %{"versions" => [_, %{"key" => key}]} = hd(list()["rows"])
    assert key == "n-" <> b.id

    Membership.record(b, c.personal.session, 1)
    assert [%{"key" => shown, "versions" => [_, %{"key" => key}]}] = list()["rows"]
    assert {shown, key} == {"n-" <> last.id, "n-" <> a.id}
    refute inspect(list()) =~ b.id
  end

  test "makers are read together, however many artifacts and threads a page has", c do
    make = fn n ->
      {:ok, thread} = Threads.create(c.work.project, %{title: "Plan #{n}"}, by: :owner)
      ran = %{domain: :work, thread_id: thread.id, project_id: c.work.project.id}
      session = session!(c.work.agent, ran)
      node!("Note #{n}", [session], %{props: %{"session_id" => session.id}})
    end

    make.(1)
    one = queries(fn -> assert [_] = LinkedArtifacts.page_json(%{}, [:work])["rows"] end)
    nodes = Enum.map(2..12, make)
    many = queries(fn -> assert length(LinkedArtifacts.page_json(%{}, [:work])["rows"]) == 12 end)
    assert many == one

    # One picture reads its own artifact, not the library.
    assert queries(fn -> LinkedArtifacts.thumb("n-" <> hd(nodes).id, "light", [:work]) end) <= one
  end

  defp queries(fun) do
    {id, test} = {make_ref(), self()}
    count = :counters.new(1, [])
    tick = fn _, _, _, _ -> if self() == test, do: :counters.add(count, 1, 1) end
    :ok = :telemetry.attach(id, [:ontic, :repo, :query], tick, nil)
    fun.()
    :telemetry.detach(id)
    :counters.get(count, 1)
  end

  test "a filter or a search tells nothing of the other domain", c do
    node!("Work report", [c.work.session])
    node!("Diary", [c.personal.session])

    # A personal project's agent wrote in a work thread, which is work and does not name it.
    guest =
      session!(c.personal.agent, %{domain: :work, project_id: nil, thread_id: c.work.thread.id})

    node!("Guest note", [guest])

    for {field, asked} <- [
          {"q", "quillfeather"},
          {"q", "diary"},
          {"agent", "quillfeather-pm"},
          {"project", "quillfeather"}
        ],
        do: assert(list(%{field => asked}) == list(%{field => "nobody"}), "#{field}=#{asked}")

    assert Enum.sort(names()) == ["Guest note", "Work report"]
    assert names(%{"agent" => "oakfield-pm"}) == ["Work report"]
    assert names(%{"project" => "oakfield"}) != []
    refute list() |> Jason.encode!() |> String.downcase() =~ "quillfeather"
  end

  describe "a personal project that the owner opened to the link" do
    @describetag spec: "ontic.access.req.shared_project"

    setup c do
      closed = world!("Wrenfield", :personal)

      {:ok, _} =
        Projects.update_autonomy(:owner, c.personal.project, %{"linked_messages" => true})

      path = Path.join(Ontic.TestTmp.dir!("opened-artifacts"), "dot.png")
      File.write!(path, @png)
      props = %{"provider" => "file", "content_type" => "image", "path" => path}
      make = &node!(&1, &2, %{domain: :personal, props: props})
      both = [c.personal.session, closed.session]

      {:ok,
       closed: closed,
       own: c.work.project,
       work: node!("Work report", [c.work.session]),
       opened: make.("Herb bed", [c.personal.session]),
       both: make.("Diary", both),
       alone: make.("Letter", [closed.session]),
       thread: c.personal.thread.id}
    end

    test "has its artifacts, one of them and its picture there at full", c do
      link!(["work"], "full")
      key = "/n-" <> c.opened.id

      # In its thread, under its key, as an image and as a tile.
      assert %{"rows" => [%{"name" => "Herb bed"}]} = json_response(of_thread(c.thread), 200)
      assert call(key).status == 404

      assert %{"preview" => %{"kind" => "image"}} =
               json_response(call(key, %{"shared" => "1"}), 200)

      assert %{"kind" => "image"} = json_response(of_thread(c.thread, key), 200)

      for answer <- [
            of_thread(c.thread, key <> "/image"),
            call(key <> "/image"),
            call(key <> "/thumb")
          ],
          do: assert({answer.status, answer.resp_body} == {200, @png})

      # In the library beside the link's own for a machine that asks for it.
      assert names() == ["Work report"]
      assert Enum.sort(names(%{"shared" => "1"})) == ["Herb bed", "Work report"]

      assert Enum.sort(names(%{"shared" => "1", "domain" => "work"})) == [
               "Herb bed",
               "Work report"
             ]

      assert [row] = list(%{"shared" => "1", "domain" => "personal"})["rows"]
      assert %{"name" => "Herb bed", "shared" => true, "domain" => "personal"} = row
      assert row["thread"]["name"] == "Quillfeather plan"
      assert names(%{"shared" => "1", "project" => "quillfeather"}) == ["Herb bed"]
      assert names(%{"shared" => "1", "agent" => "quillfeather-pm"}) == ["Herb bed"]

      for asked <- [
            %{"project" => "wrenfield"},
            %{"agent" => "wrenfield-pm"},
            %{"q" => "wrenfield"}
          ],
          do: assert(names(Map.put(asked, "shared", "1")) == [])
    end

    test "keeps here what a closed project made too, in each list and under its key", c do
      link!(["work"], "full")
      thread = c.thread

      for node <- [c.both, c.alone], key = "/n-" <> node.id do
        for rest <- ["", "/image", "/thumb"],
            do: assert(call(key <> rest, %{"shared" => "1"}).status == 404, rest)

        for rest <- ["", "/image"], do: assert(of_thread(thread, key <> rest).status == 404, rest)
      end

      told = [list(%{"shared" => "1"}), json_response(of_thread(thread), 200)]
      refute told |> Jason.encode!() |> String.downcase() =~ ~r/diary|letter|wrenfield/
      assert of_thread(c.closed.thread.id).status == 403
    end

    test "keeps what a closed project made too after its thread moved to the link's own domain",
         c do
      link!(["work"], "full")
      {:ok, _} = Threads.attach_project(c.closed.thread, c.own)
      assert call("/n-" <> c.both.id, %{"shared" => "1"}).status == 404
      assert call("/n-" <> c.alone.id, %{"shared" => "1"}).status == 404
      assert Enum.sort(names(%{"shared" => "1"})) == ["Herb bed", "Work report"]
      assert names() == ["Work report"]
    end

    test "names it in no fact and no source of the opened project either", c do
      for node <- [c.opened, c.both] do
        {:ok, _} =
          Ontology.assert(
            {:system, :test},
            %{
              subject_id: node.id,
              predicate: "belongs_to",
              object_id: c.personal.project.node_id,
              project_id: c.personal.project.id,
              sources: [
                %{kind: :artifact, locator: %{"path" => "/gone/#{node.name}"}, title: node.name}
              ]
            },
            by_itself: true
          )
      end

      told = fn reach ->
        facts = Ontology.project_truth(c.personal.project, nil, reach)
        sources = OnticWeb.ProjectLive.Facts.sources_page(c.personal.project, nil, 50, reach)

        Enum.sort(
          for(f <- facts, do: f.subject.name) ++ for(%{source: s} <- sources, do: s.title)
        )
      end

      assert told.(nil) == ["Diary", "Diary", "Herb bed", "Herb bed"]
      assert told.({:opened, :work}) == ["Herb bed", "Herb bed"]
    end

    test "keeps them all here below full", c do
      for shares <- ["messages", "files"] do
        link!(["work"], shares)
        key = "/n-" <> c.opened.id
        assert names(%{"shared" => "1"}) == ["Work report"]
        assert names(%{"shared" => "1", "domain" => "personal"}) == []

        for rest <- ["", "/image", "/thumb"],
            do: assert(call(key <> rest, %{"shared" => "1"}).status == 404, rest)

        for rest <- ["", key, key <> "/image"],
            do: assert(of_thread(c.thread, rest).status == 403, rest)
      end
    end
  end

  test "pages are filled past what is left out, and the cursor names a row that was sent", c do
    at = &(~U[2026-12-01 10:00:00.000000Z] |> DateTime.add(-&1, :minute) |> DateTime.to_iso8601())

    for n <- 1..60 do
      {name, session} = if rem(n, 3) == 0, do: {"Row", c.work}, else: {"Diary", c.personal}
      node!("#{name} #{n}", [session.session], %{props: %{"last_published_at" => at.(n)}})
    end

    first = list(%{"limit" => "15"})
    assert length(first["rows"]) == 15
    {:ok, cursor} = Base.url_decode64(first["next"], padding: false)
    refute cursor =~ ~r/diary/i
    last = list(%{"limit" => "15", "cursor" => first["next"]})
    assert Enum.map(last["rows"], & &1["name"]) == for(n <- 48..60//3, do: "Row #{n}")
    assert last["next"] == nil
    assert length(list(%{"limit" => "15", "cursor" => "nonsense"})["rows"]) == 15
  end

  test "it answers what one shows, and an image's bytes", c do
    dir = Ontic.TestTmp.dir!("linked-artifacts")
    File.write!(Path.join(dir, "plan.md"), "# The plan")
    File.write!(Path.join(dir, "dot.png"), @png)
    note = node!("Plan", [c.work.session], %{props: %{"path" => Path.join(dir, "plan.md")}})

    image = %{
      "provider" => "file",
      "content_type" => "image",
      "path" => Path.join(dir, "dot.png")
    }

    image = node!("Dot", [c.work.session], %{props: image})

    assert %{"preview" => %{"kind" => "markdown", "source" => "# The plan"}} =
             call("/n-" <> note.id) |> json_response(200)

    assert %{"preview" => %{"kind" => "image", "width" => 1}} =
             call("/n-" <> image.id) |> json_response(200)

    answer = call("/n-#{image.id}/image")
    assert {answer.status, answer.resp_body} == {200, @png}
    assert get_resp_header(answer, "content-type") == ["image/png"]
    assert call("/n-#{note.id}/image").status == 404

    # A machine that names a byte gets the rest from there on, and one without gets the whole.
    answer = call("/n-#{image.id}/image", %{"from" => "10"})
    assert answer.resp_body == binary_part(@png, 10, byte_size(@png) - 10)
    assert get_resp_header(answer, "x-ontic-size") == [to_string(byte_size(@png))]

    # A small image is its own tile, and a note has none.
    answer = call("/n-#{image.id}/thumb", %{"theme" => "dark"})
    assert {answer.status, answer.resp_body} == {200, @png}
    assert call("/n-#{note.id}/thumb").status == 404
    pictured = for row <- list()["rows"], into: %{}, do: {row["name"], row["pictured"]}
    assert pictured == %{"Dot" => true, "Plan" => true}
  end

  test "a drawn picture goes to a link that sees its artifact, and to no other", c do
    Ontic.TestEnv.put(Thumbs, enabled: true)
    Ontic.TestEnv.put(:part_snap, Ontic.Parts.SnapStub)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Thumbs.topic())
    {name, tasks} = {:linked_thumbs_test, :linked_thumb_tasks_test}
    start_supervised!({Task.Supervisor, name: tasks, max_children: 1})
    start_supervised!({Thumbs, name: name, tasks: tasks, load: fn -> %{band: :calm} end})

    path = Path.join(Ontic.TestTmp.dir!("linked-thumbs"), "page.html")
    File.write!(path, "<h1>Page</h1>")
    page = %{props: %{"provider" => "file", "content_type" => "html", "path" => path}}
    shown = node!("Page", [c.work.session], page)
    hidden = node!("Diary", [c.personal.session], page)

    for node <- [shown, hidden] do
      row = Ontic.Artifacts.get("n-" <> node.id)
      stamp = Thumbs.stamp(row)
      Thumbs.find([row], "light", fn _, _ -> nil end, name)
      assert_receive {:artifact_thumb, %{stamp: ^stamp}}, 5_000
    end

    answer = call("/n-#{shown.id}/thumb")
    assert {answer.status, answer.resp_body} == {200, Ontic.Parts.SnapStub.png()}
    assert call("/n-#{hidden.id}/thumb").status == 404
  end

  test "a machine with no known domain gets nothing, and no agent may ask", c do
    node = node!("Work report", [c.work.session])
    assert call("", %{}, "agent_work").status == 403
    File.write!(Instances.peers_path(), "[]")
    assert call("").status == 403
    assert call("/n-" <> node.id).status == 403
    assert Repo.reload!(node)
  end
end
