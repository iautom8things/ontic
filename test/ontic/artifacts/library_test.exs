defmodule Ontic.Artifacts.LibraryTest do
  # Every session's artifacts a page at a time (ontic.artifacts.library), and what
  # the migration fills in on the nodes of before (ontic.artifacts.backfill).
  use Ontic.RuntimeCase, async: true

  @moduletag :context

  alias Ontic.{Agents, Artifacts, Ledger, Ontology, Projects, Repo, Spaces, Threads}
  alias Ontic.{ToolsHelpers, Turns}
  alias Ontic.Artifacts.Membership
  alias Ontic.Ontology.Node
  alias Ontic.Sessions.Session

  @publish "mcp__exoterm-artifacts__artifact_publish"

  defp session!(agent, attrs \\ %{}) do
    Repo.insert!(
      struct!(
        %Session{
          agent_id: agent.id,
          agent_version_id: Agents.current_version(agent).id,
          kind: :chat,
          harness: :claude,
          model: "opus",
          profile: "work",
          domain: :work,
          project_id: agent.project_id,
          status: :ended,
          started_at: DateTime.utc_now()
        },
        attrs
      )
    )
  end

  defp published!(session, seq, title, id \\ Ecto.UUID.generate()) do
    call = "c-#{System.unique_integer([:positive])}"

    events = [
      {:tool_started, %{call_id: call, name: @publish, kind: :tool}},
      {:tool_updated, %{call_id: call, status: :completed, summary: ""}}
    ]

    output = Jason.encode!(%{id: id, url: "/artifacts/#{id}", title: title})

    %{artifacts: [%{id: node}]} =
      Turns.check(session, seq, events, %{call => %{input: %{}, output: output}})

    Repo.get!(Node, node)
  end

  defp node!(name, props, attrs \\ %{}) do
    {:ok, node} =
      Ontology.create_node(
        {:system, :test},
        Map.merge(%{kind: "artifact", name: name, props: props, domain: :work}, attrs)
      )

    node
  end

  defp names(opts), do: Enum.map(Artifacts.library(opts).rows, & &1.name)
  defp found(opts), do: opts |> names() |> Enum.sort()

  describe "pages" do
    @tag spec: "ontic.artifacts.library"
    test "a cursor reads each artifact once, the newest first, also when they share a time" do
      for {name, at} <- [{"a", 1}, {"b", 2}, {"c", 2}, {"d", 2}, {"e", 3}] do
        node!(name, %{"last_published_at" => "2026-12-0#{at}T10:00:00.000000Z"})
      end

      first = Artifacts.library(limit: 2)
      second = Artifacts.library(limit: 2, cursor: first.next_cursor)
      last = Artifacts.library(limit: 2, cursor: second.next_cursor)

      read = for page <- [first, second, last], row <- page.rows, do: row.name
      assert hd(read) == "e"
      assert List.last(read) == "a"
      assert Enum.sort(read) == ~w(a b c d e)
      assert {first.total, second.total, last.next_cursor} == {5, nil, nil}

      # One name in both domains, at one time.
      at = %{"last_published_at" => "2026-12-09T10:00:00.000000Z"}
      for domain <- [:work, :personal], do: node!("twin", at, %{domain: domain})
      one = Artifacts.library(limit: 1)
      two = Artifacts.library(limit: 1, cursor: one.next_cursor)

      assert Enum.sort(for page <- [one, two], row <- page.rows, do: {row.name, row.domain}) ==
               [{"twin", :personal}, {"twin", :work}]
    end

    @tag spec: "ontic.artifacts.library"
    test "a put away artifact and a hold's receipt stay out, by page and by key" do
      shown = node!("Shown", %{"url" => "https://example.org/x"})
      held = node!("Draft", %{"hold" => "h-1", "url" => "https://example.org/y"})
      gone = node!("Gone", %{})

      {:ok, _} =
        Ledger.transact({:system, :test}, "Put away", fn _change ->
          gone |> Ecto.Changeset.change(retired_at: DateTime.utc_now()) |> Repo.update()
        end)

      assert names([]) == ["Shown"]
      assert %{name: "Shown", provider: "link"} = Artifacts.get("n-" <> shown.id)

      for key <- ["n-" <> held.id, "n-" <> gone.id, "n-nope", "p-1"],
          do: refute(Artifacts.get(key))
    end
  end

  # What the nodes of before hold: one session's report with its test copies, and a widget
  # shown three times.
  defp stored!(session, later) do
    at = &"2026-12-28T1#{&1}:00:00.000000Z"
    made = &%{"session_id" => &1.id, "last_published_at" => at.(&2)}
    file = &%{"provider" => "file", "content_type" => "html", "path" => &1}

    copies = for name <- ~w(light dark m p0 p1), do: {name <> ".html", "/tmp/shot/#{name}.html"}

    for {name, path} <- [{"report.html", "/srv/app/plans/report.html"} | copies],
        do:
          name
          |> node!(Map.merge(file.(path), made.(session, 1)))
          |> Membership.record(session, 1)

    for {title, session, hour} <- [
          {"The review", session, 2},
          {"The review (corrected)", session, 3},
          {"The review (totals corrected)", later, 4}
        ] do
      widget = %{"provider" => "widget", "content_type" => "html", "title" => title}
      node = node!(title, Map.merge(widget, made.(session, hour)))
      Membership.record(node, session, hour)
      node
    end
  end

  describe "one tile for each artifact" do
    @tag spec: "ontic.artifacts.versions"
    @tag spec: "ontic.artifacts.scratch"
    test "stored test copies and older versions leave the pages, the count and the scopes", %{
      seeded: s
    } do
      session = session!(s.chief)
      # The chat goes on in a second session.
      [one, two, three] = stored!(session, session!(s.chief))
      newest = "The review (totals corrected)"

      first = Artifacts.library(limit: 1)
      second = Artifacts.library(limit: 1, cursor: first.next_cursor)

      assert {[%{name: ^newest} = row], 2} = {first.rows, first.total}
      assert {["report.html"], nil} = {Enum.map(second.rows, & &1.name), second.next_cursor}
      assert Enum.map(row.versions, & &1.key) == for(n <- [three, two, one], do: "n-" <> n.id)
      refute is_map_key(hd(second.rows), :versions)

      assert found(q: "review") == [newest]
      assert found(q: "/tmp/shot") == []
      assert found(source: "disk") == ["report.html"]

      scope = {:thread, {:chat, s.chief.id}}
      assert Enum.map(Artifacts.list(scope), & &1.name) == [newest, "report.html"]
      assert Artifacts.count(scope) == 2

      # Nothing was changed, and an older one still opens with the others beside it.
      assert %{name: "The review", versions: [_, _, _]} = Artifacts.get("n-" <> one.id)
      assert [%{name: "The review"}] = Artifacts.library(id: one.id).rows
      assert Repo.reload!(one).props == one.props
    end

    @tag spec: "ontic.artifacts.versions"
    test "a version the reader may not see neither stands for one they may nor is counted", %{
      seeded: s
    } do
      session = session!(s.chief)
      [one, two, three] = stored!(session, session)
      without = fn gone -> &Enum.reject(&1, fn node -> node.id in gone end) end

      assert [%{name: "The review (corrected)", versions: [_, _]} | _] =
               Artifacts.library(keep: without.([three.id])).rows

      assert [%{name: "The review"} = alone | _] =
               Artifacts.library(keep: without.([two.id, three.id])).rows

      refute is_map_key(alone, :versions)
      assert alone.key == "n-" <> one.id
    end

    @tag spec: "ontic.artifacts.versions"
    test "an artifact asked by its id is told apart in its own conversation, or not at all", %{
      seeded: s
    } do
      session = session!(s.chief)
      [one, _two, three] = stored!(session, session)
      other = session!(s.pm)
      props = %{"title" => "The review (final)", "session_id" => other.id}
      Membership.record(node!("Elsewhere", props), other, 1)

      assert [%{versions: [%{key: key}, _, _]}] = Artifacts.library(id: one.id).rows
      assert key == "n-" <> three.id
      assert [row] = Artifacts.library(id: one.id, versions: false).rows
      refute is_map_key(row, :versions)
      assert Artifacts.library(id: "nope").rows == []
    end

    @tag spec: "ontic.artifacts.scratch"
    test "a scratch page linked by hand or by an agent stays", %{seeded: s} do
      session = session!(s.pm)
      props = %{"path" => "/tmp/a/queue.html"}
      node!("By hand", props)
      made = Map.merge(props, %{"path" => "/tmp/b/queue.html", "session_id" => session.id})
      related = node!("Related", made)
      node!("Left behind", %{made | "path" => "/tmp/c/queue.html"})

      {:ok, _} =
        Ontology.assert({:system, :test}, %{
          subject_id: s.triage.node_id,
          predicate: "relates_to",
          object_id: related.id,
          project_id: s.triage.id
        })

      assert found([]) == ["By hand", "Related"]
    end
  end

  describe "filters" do
    @tag spec: "ontic.artifacts.library"
    test "images, charts and sites each filter alone, and sources by where they live" do
      node!("Report", %{"url" => "https://exoterm.dev/artifacts/1"})
      node!("Brief", %{"url" => "https://claude.ai/artifact/2"})
      node!("page.html", %{"path" => "/x/page.html"})
      node!("shot.png", %{"path" => "/x/shot.png"})
      node!("week.md", %{"path" => "/x/week.md"})
      node!("Layout", %{"provider" => "widget", "content_type" => "html"})
      node!("Retries", %{"provider" => "chart", "content_type" => "chart"})
      node!("Desk", %{"provider" => "codex_site", "content_type" => "site"})
      node!("data.csv", %{"path" => "/x/data.csv"})

      for {kind, names} <- [
            {"page", ["Brief", "Report", "page.html"]},
            {"widget", ["Layout"]},
            {"chart", ["Retries"]},
            {"image", ["shot.png"]},
            {"note", ["week.md"]},
            {"site", ["Desk"]}
          ] do
        assert found(kind: kind) == names
        for row <- Artifacts.library(kind: kind).rows, do: assert(Artifacts.kind(row) == kind)
      end

      assert found(source: "disk") == ["data.csv", "page.html", "shot.png", "week.md"]
      assert found(source: "widgets") == ["Layout", "Retries"]
      assert found(source: "exoterm") == ["Report"]
      assert found(source: "claude") == ["Brief"]
      assert found(source: "codex") == ["Desk"]
      assert found(source: "disk", kind: "image") == ["shot.png"]
      assert length(names(kind: "other", source: "other")) == 9
    end

    @tag spec: "ontic.artifacts.library"
    test "every word is found in the name, place, summary, project or thread, in any case", %{
      seeded: s
    } do
      {:ok, thread} = Threads.create(s.triage, %{title: "Poller retries"}, by: :owner)
      published!(session!(s.pm, %{thread_id: thread.id}), 1, "Weekly report")
      node!("Layout", %{"path" => "/srv/desk/100%_done.html", "summary" => "Queue by hour"})

      assert found(q: "WEEKLY poller") == ["Weekly report"]
      assert found(q: s.triage.name) == ["Weekly report"]
      assert found(q: s.pm.name) == ["Weekly report"]
      assert found(q: "exoterm.dev report") == ["Weekly report"]
      assert found(q: "desk hour") == ["Layout"]
      assert found(q: "100%_") == ["Layout"]
      # Not patterns: a word is read as it is typed.
      assert found(q: "1%e") == []
      assert found(q: "weekly hour") == []
      assert length(names(q: "  ")) == 2
    end

    @tag spec: "ontic.artifacts.library"
    test "a project and an agent filter by slug or id, and one nobody has shows none", %{
      seeded: s
    } do
      published!(session!(s.pm), 1, "By the PM")
      published!(session!(s.chief, %{project_id: s.triage.id}), 1, "By the chief")
      published!(session!(s.chief, %{project_id: nil}), 2, "No project")

      assert found(project: "triage") == ["By the PM", "By the chief"]
      assert found(project: s.triage.id) == ["By the PM", "By the chief"]
      assert found(agent: s.chief.slug) == ["By the chief", "No project"]
      assert found(agent: s.chief.id, project: "triage") == ["By the chief"]
      assert Artifacts.library(project: "nobody").total == 0
      assert found(agent: "nobody") == []

      assert %{projects: [%{slug: "triage"}], agents: agents} = Artifacts.library_makers(:all)
      assert Enum.sort(Enum.map(agents, & &1.slug)) == Enum.sort([s.pm.slug, s.chief.slug])
    end
  end

  describe "the focus" do
    @tag spec: "ontic.artifacts.library"
    test "a domain never shows the other's rows, names or makers", %{seeded: s} do
      {:ok, home} = Projects.create(:owner, %{name: "Home reports", domain: :personal})
      published!(session!(s.pm), 1, "Work report")
      private = session!(s.chief, %{project_id: home.id, domain: :personal})
      published!(private, 1, "Private report")
      node!("Loose work", %{})
      node!("Loose private", %{}, %{domain: :personal})
      # A work node that came to name a personal project belongs to neither.
      crossed = node!("Crossed", %{})

      {:ok, _} =
        Ledger.transact({:system, :test}, "Moved", fn _change ->
          crossed |> Ecto.Changeset.change(project_id: home.id) |> Repo.update()
        end)

      work = {:domain, :work}
      personal = {:domain, :personal}
      assert found(focus: work) == ["Loose work", "Work report"]
      assert found(focus: personal) == ["Loose private", "Private report"]
      assert length(names(focus: :all)) == 5
      assert found(focus: work, project: home.id) == []
      assert found(focus: work, q: "Home reports") == []
      assert Artifacts.library(focus: work).total == 2

      assert %{projects: [%{slug: "triage"}], agents: [%{slug: pm}]} =
               Artifacts.library_makers(work)

      assert pm == s.pm.slug
      assert %{projects: [%{name: "Home reports"}]} = Artifacts.library_makers(personal)
    end

    @tag spec: "ontic.artifacts.library"
    test "a space shows its projects and its domain's rows of no project" do
      {:ok, space} = Spaces.create(:work, "Billing")
      {:ok, inside} = Projects.create(:owner, %{name: "Invoices", domain: :work})
      {:ok, outside} = Projects.create(:owner, %{name: "Search", domain: :work})
      Spaces.move_project(inside.id, space.id)
      node!("In", %{}, %{project_id: inside.id})
      node!("Out", %{}, %{project_id: outside.id})
      node!("Loose", %{})
      node!("Private", %{}, %{domain: :personal})

      assert found(focus: {:space, space.id}) == ["In", "Loose"]
      assert [%{name: "Invoices"}] = Artifacts.library_makers({:space, space.id}).projects
    end
  end

  describe "the names of another domain" do
    # A work project whose lead made a report and was then moved to a personal one.
    setup do
      ToolsHelpers.clean_secrets(%{})
      [work, home] = for d <- [:work, :personal], do: project!("#{d} desk", d)
      agent = Projects.Lead.lead(work)
      {:ok, thread} = Threads.create(work, %{title: "Quiet merger"}, by: :owner)
      node = published!(session!(agent, %{thread_id: thread.id}), 1, "Report")
      %{home: home, agent: agent, thread: thread, node: node}
    end

    defp project!(name, domain) do
      {:ok, project} = Projects.create(:owner, %{name: name, domain: domain})
      {:ok, _} = Projects.Lead.ensure(:owner, project)
      Projects.get(project.id, as: :owner)
    end

    defp move!(row, changes) do
      {:ok, _} =
        Ledger.transact({:system, :test}, "Moved", fn _change ->
          row |> Ecto.Changeset.change(changes) |> Repo.update()
        end)
    end

    defp named(c, focus) do
      %{rows: [row]} = Artifacts.library(focus: focus)
      agents = Artifacts.library_makers(focus).agents

      %{
        thread: row.thread && row.thread.name,
        open: Artifacts.get("n-" <> c.node.id, focus).thread != nil,
        agent: c.agent.slug in Enum.map(agents, & &1.slug),
        found: found(focus: focus, q: "merger")
      }
    end

    @tag spec: "ontic.artifacts.library"
    test "an agent moved to the other domain is no option, and its thread has no name", c do
      work = {:domain, :work}
      shown = %{thread: "Quiet merger", open: true, agent: true, found: ["Report"]}
      hidden = %{thread: nil, open: false, agent: false, found: []}
      assert named(c, work) == shown

      move!(c.agent, project_id: c.home.id)
      assert named(c, work) == hidden
      assert named(c, :all) == shown
    end

    @tag spec: "ontic.artifacts.library"
    test "a thread moved to the other domain has no name, and its agent still shows", c do
      move!(c.thread, project_id: c.home.id)

      assert named(c, {:domain, :work}) == %{thread: nil, open: false, agent: true, found: []}
    end

    @tag spec: "ontic.artifacts.library"
    test "a thread of a personal project on a work login has its name there alone", c do
      personal = Projects.Lead.lead(c.home)
      {:ok, thread} = Threads.create(c.home, %{title: "Seed order"}, by: :owner)
      published!(session!(personal, %{thread_id: thread.id}), 1, "Garden plan")

      home = {:domain, :personal}
      assert [%{thread: %{name: "Seed order"}}] = Artifacts.library(focus: home).rows
      assert found(focus: home, q: "seed order") == ["Garden plan"]
      assert found(focus: home, agent: personal.id) == ["Garden plan"]
      assert [%{slug: slug}] = Artifacts.library_makers(home).agents
      assert slug == personal.slug

      work = {:domain, :work}
      assert found(focus: work) == ["Report"]
      assert found(focus: work, q: "seed order") == []
      assert found(focus: work, agent: personal.id) == []
      assert Artifacts.library(focus: work).total == 1
      refute personal.slug in Enum.map(Artifacts.library_makers(work).agents, & &1.slug)
    end

    @tag spec: "ontic.artifacts.library"
    test "a credit names no agent of the other domain or of another space", c do
      node = node!("Credited", %{})
      personal = Projects.Lead.lead(c.home)

      for agent <- [personal, c.agent],
          do: Repo.insert!(%Artifacts.Membership{artifact_id: node.id, agent_id: agent.id})

      slugs = fn focus -> Enum.map(Artifacts.library_makers(focus).agents, & &1.slug) end
      assert slugs.({:domain, :work}) == [c.agent.slug]
      assert Enum.sort(slugs.(:all)) == Enum.sort([c.agent.slug, personal.slug])

      {:ok, space} = Spaces.create(:work, "Elsewhere")
      assert slugs.({:space, space.id}) == []
    end
  end

  @tag spec: "ontic.artifacts.library"
  test "an agent of no project is named by its login's domain, and one with no mark is work" do
    for {slug, profile} <- [
          {"loose-work", "work"},
          {"loose-new", "nobody-marked"},
          {"loose-mine", "personal"}
        ] do
      {:ok, %{agent: agent}} =
        Agents.create(:owner, %{
          slug: slug,
          name: slug,
          kind: :chat,
          harness: :claude,
          model: "opus",
          profile: profile,
          permission: :ask
        })

      for domain <- [:work, :personal],
          do: published!(session!(agent, %{domain: domain}), 1, "#{slug} #{domain}")
    end

    named = fn domain ->
      focus = {:domain, domain}
      threads = for %{thread: %{name: name}} <- Artifacts.library(focus: focus).rows, do: name
      {Enum.map(Artifacts.library_makers(focus).agents, & &1.slug), Enum.sort(threads)}
    end

    assert named.(:personal) == {["loose-mine"], ["loose-mine"]}
    assert named.(:work) == {["loose-new", "loose-work"], ["loose-new", "loose-work"]}
  end

  describe "a name that is a link" do
    @tag spec: "ontic.artifacts.library"
    test "loses its query and fragment, stored before or now, and opens whole", %{seeded: s} do
      url = "https://claude.ai/artifact/plan?token=secret"
      call = "c-1"

      events = [
        {:tool_started, %{call_id: call, name: "Artifact", kind: :tool}},
        {:tool_updated, %{call_id: call, status: :completed, summary: ""}}
      ]

      Turns.check(session!(s.pm), 1, events, %{call => %{input: %{}, output: url}})
      assert [%{name: "https://claude.ai/artifact/plan", url: ^url}] = Artifacts.library().rows
      assert Repo.get_by!(Node, name: "https://claude.ai/artifact/plan").props["url"] == url

      old =
        node!("https://example.org/old#key=secret", %{
          "url" => "https://example.org/old#key=secret"
        })

      assert Artifacts.get("n-" <> old.id).name == "https://example.org/old"
      assert Artifacts.bare("httpd? A guide") == "httpd? A guide"
    end
  end

  describe "where a row came from" do
    @tag spec: "ontic.artifacts.origin"
    test "the first turn stays when later ones make it again", %{seeded: s} do
      {first, later} = {session!(s.pm), session!(s.pm)}
      id = Ecto.UUID.generate()
      published!(first, 2, "Report", id)
      assert [%{origin: nil}] = Artifacts.library().rows

      published!(later, 5, "Report", id)
      published!(later, 7, "Report", id)

      assert [%{session_id: now, turn_seq: 7} = row] = Artifacts.library().rows
      assert now == later.id
      assert Artifacts.updated?(row)
      assert %{turn_seq: 2} = row.origin
      assert Artifacts.turn_path(row.origin) =~ "?turn=2&session=#{first.id}"
    end

    @tag spec: "ontic.artifacts.origin"
    test "one from before that was kept names no first turn", %{seeded: s} do
      id = Ecto.UUID.generate()
      node = published!(session!(s.pm), 2, "Report", id)
      props = Map.drop(node.props, ["created_session_id", "created_turn_seq"])
      {:ok, _} = Ontology.put_props({:system, :test}, node, props)
      node = published!(session!(s.pm), 3, "Report", id)

      refute is_map_key(node.props, "created_session_id")
      assert [%{origin: nil, turn_seq: 3, updated: true}] = Artifacts.library().rows
    end
  end

  describe "nodes with no facts" do
    @tag spec: "ontic.artifacts.backfill"
    test "a new node is stored with where it lives and when" do
      node = node!("shot.png", %{"path" => "/x/shot.png"})

      assert %{"provider" => "file", "content_type" => "image", "last_published_at" => at} =
               node.props

      assert {:ok, _at, 0} = DateTime.from_iso8601(at)
    end

    @tag spec: "ontic.artifacts.backfill"
    test "the migration fills in what the page read from the place, once, and keeps what is there" do
      places = [
        %{"url" => "https://claude.ai/artifact/a"},
        %{"url" => "https://exoterm.example.org/artifacts/b", "path" => "/x/b.md"},
        %{"url" => "https://example.org/exoterm", "path" => "/x/c.HTML"},
        %{"url" => "https://example.org/d", "path" => "d.md"},
        %{"url" => "https://example.org/e"},
        %{"path" => "/vault/f.md"},
        %{"path" => "/x/g.jpeg"},
        %{"path" => "/x/h.csv"},
        %{"title" => "i"}
      ]

      old = for {place, i} <- Enum.with_index(places), do: bare!("old #{i}", place)
      kept = bare!("kept", %{"path" => "/x/k.md", "provider" => "file"})
      held = bare!("held", %{"hold" => "h-2"})

      migrate!()

      for {node, place} <- Enum.zip(old, places) do
        %{provider: provider, content_type: type} = Artifacts.facts(place)

        assert Repo.reload!(node).props ==
                 Map.merge(place, %{
                   "provider" => provider,
                   "content_type" => type,
                   "last_published_at" => DateTime.to_iso8601(node.inserted_at)
                 })
      end

      assert %{"provider" => "file", "content_type" => "markdown"} = Repo.reload!(kept).props
      assert Repo.reload!(held).props == held.props

      before = Repo.all(from n in Node, select: {n.id, n.props})
      migrate!()
      assert Repo.all(from n in Node, select: {n.id, n.props}) == before
    end
  end

  # As Ontic stored a node before it kept these facts.
  defp bare!(name, props) do
    {:ok, node} = Ontology.put_props({:system, :test}, node!(name, props), props)
    node
  end

  # The statement of this build's own migration.
  defp migrate! do
    dir = if inspect(Repo.__adapter__()) =~ "Postgres", do: "repo", else: "sqlite"
    [path] = Path.wildcard("priv/#{dir}/migrations/*_index_artifacts_by_publish_time.exs")
    source = File.read!(path)
    [_, unfilled] = Regex.run(~r/@unfilled """\n(.*?)"""/s, source)
    [_, sql] = Regex.run(~r/ledgered\("""\n(.*?)"""\)/s, source)

    {:ok, _} =
      Ledger.transact({:system, :test}, "Fill", fn _change ->
        {:ok, Repo.query!(String.replace(sql, ~S|#{@unfilled}|, unfilled), [], write: true)}
      end)
  end
end
