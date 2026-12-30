Code.require_file("../../ontic/workers/helpers.exs", __DIR__)

defmodule OnticWeb.RailFiltersTest do
  # What narrows the sidebar: the project filter on the open project's row
  # (ontic.web.shell.req.project_filter), and the domain focus over the machine
  # strip (ontic.web.shell.req.machine_strip).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ontic.WorkersHelpers, only: [insert_worker!: 1, worker_session!: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FleetStub, Projects, Threads, ToolsHelpers}
  alias OnticWeb.{DomainFocus, MachineStrip}

  setup :register_and_log_in_owner

  defp project!(name, domain, s) do
    u = System.unique_integer([:positive])
    slug = "#{name}-#{u}"
    {:ok, project} = Projects.create(:owner, %{name: slug, slug: slug, domain: domain})
    {:ok, project} = Projects.update(:owner, project, %{rail_pinned: true})
    version = Agents.current_version(s.chief)

    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: slug <> "-pm",
        name: slug <> " PM",
        kind: :chat,
        project_id: project.id,
        harness: version.harness,
        model: version.model,
        profile: version.profile,
        permission: version.permission,
        tools: version.tools
      })

    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: pm.id})
    %{slug: slug, project: project, pm: pm, row: "#rail #thread-row-" <> pm.slug}
  end

  # A linked machine with `agents`, as its last snapshot said, and no process.
  defp peer!(name, domains, agents, fields \\ %{}) do
    FleetStub.peer!(
      name,
      Map.merge(
        %{
          status: :online,
          last_seen_at: DateTime.utc_now(),
          allowed_domains: domains,
          snapshot: %{"waiting" => [], "agents" => agents, "workers" => []}
        },
        fields
      )
    )
  end

  defp agent(slug, attrs) do
    now = DateTime.to_iso8601(DateTime.utc_now())

    Map.merge(
      %{
        "key" => "chat:" <> slug,
        "slug" => slug,
        "name" => slug,
        "presence" => "working",
        "harness" => "claude",
        "domain" => "work",
        "open" => true,
        "last_active_at" => now,
        "created_at" => now
      },
      attrs
    )
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp focus(view, focus) do
    DomainFocus.set(focus)
    render(view)
    render(view)
  end

  describe "the two panes" do
    @tag spec: ["ontic.web.shell.req.rail_split", "ontic.web.shell.req.rail_project_search"]
    test "Projects stands outside the threads' scroll, with its search and New project in its head",
         %{conn: conn} do
      s = ToolsHelpers.seed!()
      cedar = project!("cedar", :work, s)
      view = page(conn, "/projects/" <> cedar.slug)

      refute has_element?(view, "#rail-scroll #rail-projects")
      refute has_element?(view, "#rail-sessions #rail-projects")
      assert has_element?(view, "#rail-sessions > #rail-head")
      assert has_element?(view, "#rail-projects-list #nav-projects-" <> cedar.slug)
      # The box that opens a row's menu holds both panes.
      assert has_element?(view, "#rail-menus > #rail-sessions ~ #rail-projects")

      assert has_element?(
               view,
               "#rail-split-handle[aria-orientation=horizontal][aria-controls=rail-projects]"
             )

      head = "#rail-projects-head "
      assert has_element?(view, head <> "#rail-projects-toggle[aria-expanded=true]", "Projects")
      assert has_element?(view, head <> "#rail-projects-search[aria-label='Find a project']")

      assert has_element?(
               view,
               head <> "#nav-new-project[href='/projects/new'][aria-label='New project']"
             )

      view |> element("#rail-select") |> render_click()
      assert has_element?(view, "#rail-sessions > #rail-select-bar")
    end

    @tag spec: "ontic.web.shell.req.rail_split"
    test "the split's script comes from a file, before the first paint", %{conn: conn} do
      scripts = conn |> get("/projects") |> html_response(200) |> LazyHTML.from_document()
      assert [boot] = scripts |> LazyHTML.query("head script:not([defer])") |> Enum.to_list()
      assert [src] = LazyHTML.attribute(boot, "src")
      assert src =~ "/assets/js/boot.js"
    end
  end

  describe "the project filter" do
    setup do
      s = ToolsHelpers.seed!()
      %{s: s, cedar: project!("cedar", :work, s), garden: project!("garden", :personal, s)}
    end

    @tag spec: "ontic.web.shell.req.project_filter"
    test "only the open project's row offers it, between the name and the tag, and it narrows every section",
         %{conn: conn, cedar: cedar, garden: garden} do
      {:ok, thread} = Threads.create(cedar.project, %{title: "Saw the planks"})
      ToolsHelpers.session!(cedar.pm, %{thread_id: thread.id, project_id: cedar.project.id})

      for {ref, %{project: project}} <- [{"cedar-w1", cedar}, {"garden-w1", garden}] do
        insert_worker!(%{
          ticket_ref: ref,
          board: "b",
          repo: "/tmp/b",
          status: :started,
          project_id: project.id
        })

        worker_session!(ref, %{project_id: project.id})
      end

      # What waits elsewhere is hidden too, and put away threads count by project.
      ToolsHelpers.session!(garden.pm, %{status: :ended, end_reason: :crashed})
      {:ok, theirs} = Threads.create(garden.project, %{title: "Buy the seeds"})
      {:ok, _} = Threads.settle(theirs)
      {:ok, done} = Threads.create(cedar.project, %{title: "Buy the planks"})
      {:ok, _} = Threads.settle(done)

      view = page(conn, "/projects")
      refute has_element?(view, "[id^=filter-nav-projects-]")

      view = page(conn, "/projects/" <> cedar.slug)
      button = "#filter-nav-projects-" <> cedar.slug
      assert has_element?(view, button <> "[aria-pressed=false]")
      refute has_element?(view, "#filter-nav-projects-" <> garden.slug)
      refute has_element?(view, "#rail-project-filter")

      # The link's columns: the glyph, the name, the button's room, the tag.
      assert [_glyph, name, _room, tag] =
               view
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.query("#nav-projects-#{cedar.slug} > *")
               |> Enum.map(&String.trim(LazyHTML.text(&1)))

      assert {name, tag} == {cedar.slug, "Work"}
      older = rail_text(view, "#rail-older-count")

      view |> element(button) |> render_click()
      assert_push_event(view, "rail-project", %{project: kept})
      assert kept == "work:" <> cedar.slug
      assert has_element?(view, button <> "[aria-pressed=true]")
      assert has_element?(view, "#rail-project-filter[aria-pressed=true]", "Only " <> cedar.slug)
      assert has_element?(view, cedar.row)
      refute has_element?(view, garden.row)
      refute has_element?(view, "#rail #thread-row-garden-w1")
      refute has_element?(view, "#rail #thread-row-chief-of-staff")
      refute has_element?(view, "#rail-needs-you")
      assert has_element?(view, "#rail-older-count", "1")
      view |> element("#rail-older-toggle") |> render_click()
      assert has_element?(view, "#rail-older-rows #thread-row-" <> done.id)
      refute has_element?(view, "#rail-older-rows #thread-row-" <> theirs.id)
      view |> element("#rail-older-toggle") |> render_click()
      assert has_element?(view, "#rail-older-count", "1")
      assert drawn?(view, "cedar-w1")
      assert drawn?(view, thread.id)

      view |> element(button) |> render_click()
      assert_push_event(view, "rail-project", %{project: nil})
      assert has_element?(view, garden.row)
      assert has_element?(view, "#rail-needs-you " <> String.trim_leading(garden.row, "#rail "))
      refute has_element?(view, "#rail-project-filter")
      assert rail_text(view, "#rail-older-count") == older
    end

    @tag spec: "ontic.web.shell.req.project_filter"
    test "the tab keeps it into a thread, where the open thread of another project stands apart",
         %{conn: conn, cedar: cedar, garden: garden} do
      conn = put_connect_params(conn, %{"rail_project" => "work:" <> cedar.slug})
      view = page(conn, "/chat/" <> cedar.pm.slug)
      button = "#filter-nav-projects-" <> cedar.slug
      assert has_element?(view, cedar.row <> "[aria-current=page]")
      assert has_element?(view, button <> "[aria-pressed=true]")
      refute has_element?(view, garden.row)
      refute has_element?(view, "#rail-elsewhere")

      view = page(conn, "/chat/" <> garden.pm.slug)
      assert has_element?(view, "#rail-elsewhere h2", "Open outside " <> cedar.slug)
      assert has_element?(view, "#rail-elsewhere #thread-row-" <> garden.pm.slug)

      # One tap at the head of the list brings everything back.
      view |> element("#rail-project-filter") |> render_click()
      refute has_element?(view, "#rail-elsewhere")
      refute has_element?(view, button)
      assert has_element?(view, garden.row)

      # Another project's button moves the filter there.
      view = page(conn, "/projects/" <> garden.slug)
      view |> element("#filter-nav-projects-" <> garden.slug) |> render_click()
      assert has_element?(view, garden.row)
      refute has_element?(view, cedar.row)
      refute has_element?(view, button)

      # A project the rail does not list, such as a deleted one, filters nothing.
      conn = put_connect_params(conn, %{"rail_project" => "work:gone"})
      view = page(conn, "/projects")
      assert has_element?(view, cedar.row)
      refute has_element?(view, "#rail-project-filter")
    end

    @tag spec: "ontic.web.shell.req.project_filter"
    test "a focus that hides the project clears it, for good", %{
      conn: conn,
      cedar: cedar,
      garden: garden
    } do
      view = page(conn, "/projects/" <> cedar.slug)
      button = "#filter-nav-projects-" <> cedar.slug
      view |> element(button) |> render_click()
      focus(view, :work)
      assert has_element?(view, button <> "[aria-pressed=true]")

      focus(view, :personal)
      assert has_element?(view, garden.row)
      refute has_element?(view, "#rail-project-filter")
      # The open project's row stays, and has nothing to filter.
      assert has_element?(view, "#nav-projects-" <> cedar.slug)
      refute has_element?(view, button)

      focus(view, :all)
      refute has_element?(view, "#rail-project-filter")
      assert has_element?(view, button <> "[aria-pressed=false]")
    end

    @tag spec: "ontic.web.shell.req.project_filter"
    test "a linked project's row has it before the machine's name, and it takes the workers of every machine",
         %{conn: conn, cedar: cedar} do
      FleetStub.use_stub!()

      test = self()
      away = &Map.merge(agent(&1, %{"open" => false, "tuck" => "settled"}), &2)

      snapshot = %{
        "waiting" => [],
        "projects" => [%{"slug" => "larch", "domain" => "work"}],
        "agents" => [
          agent("larch-pm", %{"project_slug" => "larch", "project_name" => "larch"}),
          agent("larch-w1", %{"key" => "worker:larch-w1"}),
          agent("other-pm", %{"project_slug" => "other", "project_name" => "other"})
        ],
        "workers" => [
          %{"ref" => "larch-w1", "title" => "Fell", "state" => "running", "project" => "larch"}
        ],
        "put_away" => %{"settled" => 60, "snoozed" => 1}
      }

      FleetStub.online!("annex", snapshot, fn conn ->
        params = Plug.Conn.fetch_query_params(conn).query_params
        send(test, {:asked, conn.request_path, params})

        Req.Test.json(conn, %{
          "project" => params["project"],
          "rows" => [away.("larch-old", %{"project_slug" => "larch"})],
          "counts" => %{"settled" => 600, "snoozed" => 0},
          "cut" => true
        })
      end)

      conn = put_connect_params(conn, %{"rail_project" => "work:larch"})
      view = page(conn, "/projects")
      button = "#filter-peer-project-annex--larch"
      assert has_element?(view, button <> "[aria-pressed=true]")
      assert has_element?(view, "#rail #peer-thread-annex--larch-pm")
      assert has_element?(view, "#rail #peer-thread-annex--larch-w1")
      refute has_element?(view, "#rail #peer-thread-annex--other-pm")
      refute has_element?(view, cedar.row)

      # That machine picks the project's threads and counts them, and it is asked once.
      asked = %{"count" => "50", "project" => "larch", "domain" => "work"}
      assert_receive {:asked, "/peer/v1/operator/rows", ^asked}, 2_000
      older = fn count -> has_element?(view, "#rail-older-count", count) end
      assert Ontic.RuntimeCase.eventually(fn -> older.("600") end, 2_000)
      refute has_element?(view, "#rail-snoozed")
      view |> element("#rail-older-toggle") |> render_click()
      assert has_element?(view, "#rail-older-rows #peer-thread-annex--larch-old")
      # It lists no more than this, so no button promises the rest.
      assert has_element?(view, "#rail-older-annex-words", "599 more show only on annex.")
      refute has_element?(view, "#rail-older-annex-more")
      view |> element("#rail-older-toggle") |> render_click()
      refute_received {:asked, "/peer/v1/operator/rows", _}

      view |> element(button) |> render_click()
      assert older.("60")
      assert has_element?(view, "#rail #peer-thread-annex--other-pm")
      assert has_element?(view, cedar.row)

      view = page(conn, "/instances/annex/projects/larch")
      assert has_element?(view, "#peer-project-annex--larch[aria-current=page]")
      assert has_element?(view, button)

      # Its page lists that machine's threads, and a new focus or thread here leaves them.
      focus(view, :work)
      assert has_element?(view, button)
      send(view.pid, :fleet_refreshed)
      focus(view, :personal)
      refute has_element?(view, "#peer-project-annex--larch")
      refute has_element?(view, "#rail-project-filter")
    end

    @tag spec: ["ontic.web.shell.req.machine_tag", "ontic.web.shell.req.project_filter"]
    test "a project on this machine and a linked one has one row, under its name here",
         %{conn: conn, cedar: cedar} do
      FleetStub.use_stub!()
      both = %{"slug" => cedar.slug, "domain" => "work"}

      snapshot = %{
        "waiting" => [],
        "workers" => [],
        "agents" => [],
        "projects" => [both, %{both | "slug" => "larch"}],
        "leads" => [Map.put(both, "no_repo", true)]
      }

      FleetStub.online!("annex", snapshot)
      here = "#nav-projects-" <> cedar.slug
      view = page(conn, "/projects")
      assert has_element?(view, here, cedar.project.name)
      assert has_element?(view, "#peer-project-annex--larch")

      refute has_element?(view, "#peer-project-annex--" <> cedar.slug)

      # The page lists it once too.
      assert has_element?(view, "#peer-project-row-annex--larch")
      refute has_element?(view, "#peer-project-row-annex--" <> cedar.slug)

      # With another repository there it is another project, which has a page of its own.
      other = Map.put(both, "repo", "acme/cedar")
      there = %{status: :online, snapshot: %{snapshot | "leads" => [other]}}
      FleetStub.peer!("depot", there)
      view = page(conn, "/projects")
      assert has_element?(view, "#peer-project-depot--" <> cedar.slug)
      assert has_element?(view, "#peer-project-row-depot--" <> cedar.slug)
      refute has_element?(view, "#peer-project-annex--" <> cedar.slug)
    end

    @tag spec: ["ontic.web.shell.req.project_filter", "ontic.web.shell.req.linked_put_away"]
    test "what is put away names its project to a linked machine: a lead's chat, a thread and one of none",
         %{cedar: cedar} do
      {:ok, thread} = Threads.create(cedar.project, %{title: "Buy the planks"})
      {:ok, _} = Threads.settle(thread)
      {:ok, _} = Agents.settle(cedar.pm)
      {:ok, alone} = Threads.create_standalone(%{title: "Read the news"})
      {:ok, _} = Threads.settle(alone)

      page = &OnticWeb.Peer.PutAway.page(&1, &2, &3)
      slugs = Map.new(page.(:all, 10, nil)["rows"], &{&1["slug"], &1["project_slug"]})

      assert slugs == %{
               thread.id => cedar.slug,
               cedar.pm.slug => cedar.slug,
               alone.id => nil
             }

      # Asked for one project, it counts all of it, however few it lists, and none of another
      # domain's, by the link or by the project's own.
      two = %{"settled" => 2, "snoozed" => 0}
      none = %{"rows" => [], "counts" => %{"settled" => 0, "snoozed" => 0}}
      assert %{"rows" => [_one], "counts" => ^two} = page.(:all, 1, {:work, cedar.slug})
      assert %{"rows" => [_, _], "counts" => ^two} = page.(:work, 10, {nil, cedar.slug})
      assert page.(:all, 10, {:personal, cedar.slug}) == none
      assert page.(:personal, 10, {nil, cedar.slug}) == none
    end

    @tag spec: ["ontic.web.shell.req.project_filter", "ontic.web.shell.req.linked_put_away"]
    test "a linked project of the other domain with the same slug stays out, in the list and put away",
         %{conn: conn, cedar: cedar} do
      FleetStub.use_stub!()

      kept = fn rows, settled ->
        %{
          rows: rows,
          count: 50,
          counts: %{settled: settled, snoozed: 0},
          cut?: false,
          seen: %{"settled" => 1, "snoozed" => 0},
          failed?: false
        }
      end

      mine = %{"domain" => "personal", "project_slug" => cedar.slug}
      old = agent("same-old", Map.merge(mine, %{"open" => false, "tuck" => "settled"}))

      peer!("annex", [:work, :personal], [agent("same-pm", mine)], %{
        put_away: %{
          nil => kept.([old], 1),
          {:work, cedar.slug} => kept.([], 0),
          {:personal, cedar.slug} => kept.([old], 1)
        },
        snapshot: %{
          "waiting" => [],
          "workers" => [],
          "projects" => [%{"slug" => cedar.slug, "domain" => "personal"}],
          "agents" => [agent("same-pm", mine)],
          "put_away" => %{"settled" => 1, "snoozed" => 0}
        }
      })

      theirs = "#filter-peer-project-annex--" <> cedar.slug
      conn = put_connect_params(conn, %{"rail_project" => "work:" <> cedar.slug})
      view = page(conn, "/projects")
      assert has_element?(view, cedar.row)
      refute has_element?(view, "#rail #peer-thread-annex--same-pm")
      refute has_element?(view, "#rail-older")
      refute has_element?(view, theirs)

      conn = put_connect_params(conn, %{"rail_project" => "personal:" <> cedar.slug})
      view = page(conn, "/projects")
      assert has_element?(view, theirs <> "[aria-pressed=true]")
      refute has_element?(view, "#filter-nav-projects-" <> cedar.slug)
      assert has_element?(view, "#rail #peer-thread-annex--same-pm")
      refute has_element?(view, cedar.row)
      assert has_element?(view, "#rail-older-count", "1")
      view |> element("#rail-older-toggle") |> render_click()
      assert has_element?(view, "#rail-older-rows #peer-thread-annex--same-old")
    end

    @tag spec: ["ontic.web.shell.req.project_filter", "ontic.web.shell.req.linked_put_away"]
    test "a machine on an older Ontic says that it cannot list one project's threads", %{
      conn: conn,
      cedar: cedar
    } do
      FleetStub.use_stub!()

      snapshot = %{
        "waiting" => [],
        "workers" => [],
        "agents" => [],
        "put_away" => %{"settled" => 3, "snoozed" => 0}
      }

      FleetStub.online!("annex", snapshot, fn conn ->
        Req.Test.json(conn, %{
          "rows" => [agent("some-old", %{"open" => false, "tuck" => "settled"})],
          "counts" => snapshot["put_away"]
        })
      end)

      view =
        page(put_connect_params(conn, %{"rail_project" => "work:" <> cedar.slug}), "/projects")

      words = "annex runs an older Ontic, which cannot list one project's threads."
      assert Ontic.RuntimeCase.eventually(fn -> has_element?(view, "#rail-older") end, 2_000)
      view |> element("#rail-older-toggle") |> render_click()
      assert has_element?(view, "#rail-older-annex-words", words)
      refute has_element?(view, "#rail-older-rows [data-thread-row]")

      view |> element("#rail-project-filter") |> render_click()
      refute has_element?(view, "#rail-older-annex-words", words)
    end

    @tag spec: "ontic.web.shell.req.project_filter"
    test "an agent of a project that leads nothing carries its project, here and to a linked machine",
         %{conn: conn, s: s, cedar: cedar} do
      version = Agents.current_version(s.chief)
      {:ok, bare} = Projects.create(:owner, %{name: "Bare " <> cedar.slug, domain: :work})

      helper = fn slug, project ->
        {:ok, %{agent: agent}} =
          Agents.create(:owner, %{
            slug: "#{slug}-#{cedar.slug}",
            name: "#{slug} helper",
            kind: :chat,
            project_id: project.id,
            harness: version.harness,
            model: version.model,
            profile: version.profile,
            permission: version.permission,
            tools: version.tools
          })

        ToolsHelpers.session!(agent, %{status: :ended, end_reason: :crashed})
        agent
      end

      saws = helper.("saws", cedar.project)
      # Of a project with no lead at all.
      lone = helper.("lone", bare)

      rows = Map.new(Ontic.Agents.Presence.threads(Agents.list()), &{&1.slug, &1[:of_project]})
      assert rows[saws.slug] == {:work, cedar.slug}
      assert rows[lone.slug] == {:work, bare.slug}
      assert rows["chief-of-staff"] == nil

      sent = OnticWeb.Peer.ReadController.build_snapshot()["agents"]
      sent = Map.new(sent, &{&1["slug"], &1})
      assert %{"of_project" => slug} = sent[saws.slug]
      refute sent[saws.slug]["project_slug"]
      assert slug == cedar.slug

      # The other side reads it: a stuck one stands in Needs you under the filter.
      FleetStub.use_stub!()
      there = agent("saws-there", %{"presence" => "stuck", "of_project" => cedar.slug})
      peer!("annex", [:work], [there, agent("alone-there", %{"presence" => "stuck"})])

      view =
        page(put_connect_params(conn, %{"rail_project" => "work:" <> cedar.slug}), "/projects")

      assert has_element?(view, "#rail-needs-you #thread-row-" <> saws.slug)
      assert has_element?(view, "#rail-needs-you #peer-thread-annex--saws-there")
      refute has_element?(view, "#rail #peer-thread-annex--alone-there")
      refute has_element?(view, "#rail #thread-row-" <> lone.slug)
    end

    @tag spec: "ontic.web.shell.req.project_filter"
    test "a project with nothing recent says so with the way back", %{conn: conn, cedar: cedar} do
      {:ok, _} = Agents.settle(cedar.pm)
      conn = put_connect_params(conn, %{"rail_project" => "work:" <> cedar.slug})
      view = page(conn, "/projects")

      assert has_element?(view, "#rail-project-empty-text", "Nothing recent in #{cedar.slug}.")
      assert has_element?(view, "#rail-older-count", "1")
      view |> element("#rail-project-empty-all") |> render_click()
      refute has_element?(view, "#rail-project-empty")
      assert has_element?(view, "#rail #thread-row-chief-of-staff")
    end
  end

  # A row in the list, or folded under one that is: the fold names what it holds.
  defp drawn?(view, slug) do
    has_element?(view, "#rail-scroll #thread-row-" <> slug) or
      has_element?(view, "#rail-scroll [data-below*='#{slug}']")
  end

  defp rail_text(view, selector) do
    view |> element(selector) |> render() |> LazyHTML.from_fragment() |> LazyHTML.text()
  end

  describe "the machine strip under a domain focus" do
    defp names(peers, agents, wall) do
      peers = for {name, fields} <- peers, do: Map.merge(%{name: name, status: :online}, fields)
      strip = MachineStrip.machines([], agents, peers, nil, wall)
      {for(m <- strip.online, not m.local?, do: m.name), strip}
    end

    @tag spec: ["ontic.attention.live_operations_strip", "ontic.web.shell.req.machine_strip"]
    test "Home and the machine strip agree on worker counts and visible hosts in each focus",
         %{conn: conn} do
      ToolsHelpers.seed!()
      FleetStub.use_stub!()
      {:ok, garden} = Projects.create(:owner, %{name: "Garden", domain: :personal})

      for {ref, project_id, domain} <- [
            {"garden", garden.id, :work},
            {"studio", nil, :personal},
            {"office", nil, :work}
          ] do
        worker =
          insert_worker!(%{ticket_ref: ref, repo: ref, status: :started, project_id: project_id})

        assert is_nil(worker.domain)
        worker_session!(ref, %{project_id: project_id, domain: domain})
      end

      peer!("annex", [:work], [])
      peer!("porch", [:personal], [])
      peer!("attic", [:work], [], %{status: :offline})
      peer!("cellar", [:work], [], %{status: :degraded, database_gone: DateTime.utc_now()})
      peer!("east", [:work], [agent("review", %{"presence" => "waiting"})])
      peer!("west", [:work], [agent("build", %{"presence" => "stuck"})])

      here = Ontic.Instances.name()
      view = page(conn, "/")

      for {wall, count, quiet} <- [
            {:personal, 2, ["porch"]},
            {:work, 1, ["annex"]},
            {:all, 3, ["annex", "porch"]}
          ] do
        focus(view, wall)
        html = render_async(view) |> LazyHTML.from_fragment()

        names = fn selector, attr ->
          html |> LazyHTML.query(selector) |> LazyHTML.attribute(attr) |> Enum.sort()
        end

        online = [here, "east", "west" | quiet]
        assert names.("#rail-machines [data-machine]", "data-machine") == Enum.sort(online)
        assert has_element?(view, "#rail-machines [data-offline]", "attic")
        assert has_element?(view, "#rail-machines [data-database]", "cellar")

        assert names.("#live-ops-fleet [data-host]", "data-host") ==
                 Enum.sort(["attic", "cellar" | online])

        assert has_element?(
                 view,
                 ~s(#rail-machines [data-machine="#{here}"] [title="#{count} working"])
               )

        assert has_element?(view, ~s(#live-ops-fleet [data-host="#{here}"]), "#{count} worker")

        assert String.trim(rail_text(view, "#live-ops-workers [data-tone=quiet]")) ==
                 to_string(count)
      end
    end

    @tag spec: "ontic.attention.live_operations_strip"
    test "before a session starts, Home counts a worker by project and an unknown worker only under All" do
      ToolsHelpers.seed!()
      {:ok, garden} = Projects.create(:owner, %{name: "Garden", domain: :personal})

      insert_worker!(%{
        ticket_ref: "plant",
        repo: "garden",
        status: :starting,
        project_id: garden.id
      })

      insert_worker!(%{ticket_ref: "unknown", repo: "other", status: :queued})

      for {focus, count} <- [work: 0, personal: 1, all: 2] do
        ops = Ontic.Attention.live_operations(focus: focus, peers: [])
        assert ops.running_workers.local == count
        assert [%{workers: ^count}] = ops.hosts
      end
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "a quiet machine of the other domain leaves, and one that needs a look never does" do
      job = %{allowed_domains: [:work]}
      home = %{allowed_domains: [:personal]}
      both = %{allowed_domains: [:work, :personal]}
      peers = [job: job, home: home, both: both]

      assert {[:job, :home, :both], _} = names(peers, [], :all)
      assert {[:job, :both], _} = names(peers, [], :work)
      assert {[:home, :both], _} = names(peers, [], :personal)

      # Work that runs there does not hold it. A question or a stuck agent does.
      for {presence, shown} <- [working: [:home], waiting: [:job, :home], stuck: [:job, :home]] do
        agents = [%{instance: :job, presence: presence}]
        assert {^shown, _} = names([job: job, home: home], agents, :personal)
      end

      # One out of reach or without its database shows under every focus.
      gone = Map.merge(job, %{status: :degraded, database_gone: DateTime.utc_now()})
      peers = [far: Map.put(job, :status, :offline), gone: gone, home: home]
      assert {[:home], %{offline: [{:far, nil}], database: [:gone]}} = names(peers, [], :personal)
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "this machine follows the same rule, and rows say its name only beside another one" do
      Ontic.TestEnv.put(Ontic.Instances.Config,
        id: Ecto.UUID.generate(),
        domains: [:personal],
        seed_set: :home
      )

      here = Ontic.Instances.name()
      peer = %{name: "annex", status: :online, allowed_domains: [:work]}
      strip = &MachineStrip.machines(&1, [], [peer], nil, &2)

      assert Enum.map(strip.([], :all).online, & &1.name) == [here, "annex"]
      assert Enum.map(strip.([], :work).online, & &1.name) == ["annex"]
      assert Enum.map(strip.([], :personal).online, & &1.name) == [here]
      asks = %{slug: "a", presence: :waiting}
      assert Enum.map(strip.([asks], :work).online, & &1.name) == [here, "annex"]

      assert OnticWeb.Rail.here_tag(strip.([], :work)) == here
      assert OnticWeb.Rail.here_tag(strip.([], :personal)) == nil

      # A strip with no machine left draws nothing.
      none = MachineStrip.machines([], [], [], nil, :work)
      assert none.online == []
      assert render_component(&MachineStrip.strip/1, id: "m", machines: none) == ""
      assert render_component(&MachineStrip.folded/1, id: "m", machines: none) == ""
    end

    @tag spec: "ontic.web.shell.req.machine_strip"
    test "the rail and /threads follow every focus, and a pick that is hidden stays gone", %{
      conn: conn
    } do
      s = ToolsHelpers.seed!()
      FleetStub.use_stub!()
      peer!("annex", [:work], [agent("annex-pm", %{})])
      peer!("depot", [:personal], [agent("depot-pm", %{"domain" => "personal"})])
      peer!("attic", [:personal], [], %{status: :offline})
      {:ok, space} = Ontic.Spaces.create(:personal, "Yard")
      project!("cedar", :work, s)

      for {path, prefix} <- [{"/projects", "rail"}, {"/threads", "threads"}] do
        view = page(conn, path)
        shown? = &has_element?(view, "##{prefix}-machines-pick-#{&1}")
        assert shown?.("annex") and shown?.("depot")

        view |> element("##{prefix}-machines-pick-depot") |> render_click()
        assert has_element?(view, "##{prefix}-machines-pick-depot[aria-pressed=true]")
        assert has_element?(view, "#peer-thread-depot--depot-pm")
        refute has_element?(view, "#peer-thread-annex--annex-pm")

        focus(view, :work)
        assert shown?.("annex")
        refute shown?.("depot")
        assert has_element?(view, "##{prefix}-machines-offline", "attic")
        refute has_element?(view, "##{prefix}-machines [aria-pressed=true]")
        assert has_element?(view, "#peer-thread-annex--annex-pm")

        focus(view, {:space, space.slug})
        assert shown?.("depot")
        refute shown?.("annex")

        focus(view, :personal)
        assert shown?.("depot")
        refute shown?.("annex")

        focus(view, :all)
        assert shown?.("annex") and shown?.("depot")
        refute has_element?(view, "##{prefix}-machines [aria-pressed=true]")
      end
    end
  end
end
