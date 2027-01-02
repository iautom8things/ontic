defmodule OnticWeb.NavTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  # A router with one live route in live_session :ontic that Nav does not know.
  defmodule ReportsRouter do
    use Phoenix.Router
    import Phoenix.LiveView.Router

    live_session :ontic do
      live "/reports", OnticWeb.LookLive, :index
    end

    live_session :login do
      live "/login", OnticWeb.LoginLive, :new
    end
  end

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Evals, Ontology, Repo}
  alias Ontic.Bw.Store

  alias OnticWeb.{
    AgentLive,
    ArtifactsLive,
    CommandRoutineLive,
    LookLive,
    MemoryLive,
    Nav,
    PrsLive,
    ThreadLive,
    TicketsLive
  }

  alias OnticWeb.Live.Shell

  setup [:register_and_log_in_owner, :rail_by_attention]

  # Mounts each parent entry's page (its place, or the page `from` names)
  # and returns {child path, via id} for every via link the page lacks. A
  # via with a :param, such as session-row-:id, matches any id with its prefix.
  # `from` may name a record's page by its route, and `pages` says which one.
  defp missing_via(conn, parents, pages) do
    for entry <- parents,
        from = entry[:from] || Nav.place(entry.place).path,
        {:ok, view, _html} = live(conn, Map.get(pages, from, from)),
        _ = render_async(view),
        not has_element?(view, via_selector(entry.via)),
        do: {entry.path, entry.via}
  end

  defp via_selector(via) do
    case String.split(via, ":", parts: 2) do
      [id] -> "#" <> id
      [prefix, _param] -> "a[id^='#{prefix}'], button[id^='#{prefix}']"
    end
  end

  # An experiment with one pair of runs that ended.
  defp experiment! do
    suite = Repo.insert!(%Evals.Suite{name: "Harbor", folder: "harbor", digest: "s"})

    task =
      Repo.insert!(%Evals.Task{suite_id: suite.id, name: "Tide", path: "tide.md", digest: "t"})

    experiment =
      Repo.insert!(%Evals.Experiment{
        title: "Ask before a push",
        task_id: task.id,
        main_check: "asks first",
        harness: :claude,
        profile: "work",
        status: :running
      })

    for name <- [:today, :changed] do
      side =
        Repo.insert!(%Evals.Side{
          experiment_id: experiment.id,
          name: name,
          text_path: "#{name}.md",
          text_digest: "#{name}",
          layers: %{"sent" => []}
        })

      Repo.insert!(%Evals.Trial{
        experiment_id: experiment.id,
        side_id: side.id,
        task_id: task.id,
        pair: 1,
        status: :ended,
        ending: :finished
      })
    end

    experiment
  end

  defp hrefs(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector <> " a[href]:not([data-method])")
    |> LazyHTML.attribute("href")
  end

  @tag spec: ["ontic.web.shell.req.route_coverage", "ontic.web.shell.req.palette"]
  test "every live route in live_session :ontic has a place or a parent, and each parent page carries its via link",
       %{conn: conn} do
    # The seeds hold the Triage PM, whose row on /agents is /agents/:slug's via
    # link, and the triage project, whose row and page carry via links. A
    # session of the Triage PM gives /sessions its #session-row- link.
    Ontology.Seeds.run!()
    Ontic.ToolsHelpers.session!(Ontic.Agents.get("triage-pm"))
    on_exit(&Store.reset!/0)

    # A command routine gives /schedules its #command-open- link.
    routine =
      Ontic.Repo.insert!(%Ontic.CommandRoutines.Routine{
        name: "Nightly tests",
        script: "make test",
        domain: :personal
      })

    # An experiment gives /evals its #experiment- link, and its pair the page's own.
    # The linked machine answers with the same one.
    id = experiment!().id

    pages = %{
      "/evals/:id" => "/evals/#{id}",
      "/instances/:instance/settings" => "/instances/annex/settings",
      "/instances/:instance/setup/*page" => "/instances/annex/setup/settings",
      "/instances/:instance/agents/:slug" => "/instances/annex/agents/triage-pm",
      "/instances/:instance/projects/:slug" => "/instances/annex/projects/harbour",
      "/instances/:instance/evals" => "/instances/annex/evals",
      "/instances/:instance/evals/:id" => "/instances/annex/evals/#{id}"
    }

    # A peer's snapshot gives the rail its #peer-project- link, /threads its
    # live agent's #peer-thread- link and /workers its worker's
    # #peer-session-row- link. Its agents give /agents its #linked-agent- link.
    Ontic.FleetStub.use_stub!()

    snapshot =
      Map.put(Ontic.FleetStub.snapshot(), "capabilities", %{
        "experiments" => true,
        "eval_changes" => true,
        "eval_sweeps" => true,
        "project_sources" => true,
        "settings" => true
      })

    Ontic.FleetStub.online!("annex", snapshot, fn
      %{request_path: "/peer/v1/operator/experiments"} = conn ->
        params = Plug.Conn.fetch_query_params(conn).query_params
        {:ok, page} = OnticWeb.LinkedEvals.answer(params, [:work, :personal])
        Req.Test.json(conn, page)

      # A project there gives its page the link to its archive.
      %{request_path: "/peer/v1/projects/harbour"} = conn ->
        Req.Test.json(conn, %{"slug" => "harbour", "name" => "Harbour", "domain" => "work"})

      %{request_path: "/peer/v1/operator/projects/harbour/sources"} = conn ->
        row = %{"id" => Ecto.UUID.generate(), "label" => "Archive", "open" => ["archive", ""]}
        Req.Test.json(conn, %{"rows" => [row], "total" => 1})

      %{request_path: "/peer/v1/operator/agents/triage-pm"} = conn ->
        Req.Test.json(conn, OnticWeb.LinkedAgents.page("triage-pm", nil))

      %{request_path: "/peer/v1/operator/agents"} = conn ->
        row = %{"slug" => "triage-pm", "name" => "Triage PM", "kind" => "chat"}
        Req.Test.json(conn, %{"agents" => [row]})

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)

    Store.put_for_test(%{path: "/nav-test", domain: :personal}, [
      %{"id" => "nav-123.1", "title" => "Route coverage ticket", "status" => "open"}
    ])

    assert Nav.title(TicketsLive, :show, %{"board" => "nav-test", "id" => "nav-123.1"}) ==
             "Route coverage ticket"

    assert Nav.crumbs(CommandRoutineLive, :show, %{"id" => routine.id}) == [
             %{label: "Schedules", path: "/schedules"},
             %{label: "Nightly tests", path: "/schedules/commands/" <> routine.id}
           ]

    assert Nav.title(CommandRoutineLive, :show, %{"id" => "gone"}) == "Command routine"
    assert Nav.active(CommandRoutineLive, :show, %{}) == :schedules

    paths = Enum.map(Nav.live_routes(), & &1.path)

    assert Enum.sort(paths) ==
             [
               "/",
               "/agents",
               "/agents/:slug",
               "/agents/new",
               "/artifacts",
               "/chat/:slug",
               "/domains",
               "/evals",
               "/evals/:id",
               "/evals/:id/:task/:n",
               "/evals/new",
               "/evals/sweeps/:agent",
               "/instances",
               "/instances/:instance/agents/:slug",
               "/instances/:instance/chat/:slug",
               "/instances/:instance/evals",
               "/instances/:instance/evals/:id",
               "/instances/:instance/evals/:id/:task/:n",
               "/instances/:instance/evals/new",
               "/instances/:instance/evals/sweeps/:agent",
               "/instances/:instance/projects/:slug",
               "/instances/:instance/projects/:slug/archive",
               "/instances/:instance/schedules/commands/:id",
               "/instances/:instance/sessions/:id",
               "/instances/:instance/settings",
               "/instances/:instance/setup/*page",
               "/look",
               "/memory",
               "/projects",
               "/projects/:slug",
               "/projects/:slug/archive",
               "/projects/:slug/edit",
               "/projects/new",
               "/prs",
               "/schedules",
               "/schedules/commands/:id",
               "/sessions",
               "/sessions/:id",
               "/settings",
               "/settings/devices",
               "/settings/safety",
               "/settings/services",
               "/settings/shortcuts",
               "/terminals",
               "/threads",
               "/tickets",
               "/tickets/:board/:id",
               "/tickets/new",
               "/updates",
               "/usage",
               "/watches",
               "/workers"
             ]

    refute "/login" in paths
    assert Nav.uncovered() == []
    assert Nav.uncovered(Nav.live_routes(ReportsRouter)) == ["/reports"]
    assert missing_via(conn, Nav.parents(), pages) == []

    {:ok, tickets_view, _html} = live(conn, "/tickets")
    assert has_element?(tickets_view, "#palette-actions a[href='/tickets/new']", "New ticket")
  end

  @tag spec: ["ontic.web.shell.req.nav_registry", "ontic.web.shell.req.watches_page"]
  test "Schedules becomes Watches once a service can be connected or was, and not before" do
    assert %{label: "Schedules", path: "/schedules", icon: "hero-calendar-days"} =
             Nav.place(:schedules)

    Ontic.EventsStub.offer!(fn _wanted, _cursor -> {:error, "not read here"} end)
    assert %{label: "Watches", path: "/watches"} = Nav.place(:schedules)
    Ontic.TestEnv.put(Ontic.Events, [])
    assert %{label: "Schedules"} = Nav.place(:schedules)

    Ontic.Repo.insert!(%Ontic.Events.Source{
      provider: "harbor",
      workspace: "northstar",
      login: "robin",
      domain: :work
    })

    :ok = Ontic.Events.warm()
    assert %{label: "Watches", path: "/watches", icon: "hero-eye"} = Nav.place(:schedules)
    assert Nav.uncovered() == []

    assert [%{label: "Watches", path: "/schedules"} | _] =
             Nav.crumbs(CommandRoutineLive, :show, %{"id" => "gone"})
  end

  @tag spec: "ontic.web.shell.req.chords_and_shortcuts"
  test "no two places share a chord" do
    chords = Nav.places() |> Enum.map(& &1.chord) |> Enum.reject(&is_nil/1)

    assert chords == Enum.uniq(chords),
           "chords used twice: #{inspect(chords -- Enum.uniq(chords))}"

    assert Nav.place(:prs).chord == "r"
    assert Nav.place(:schedules).chord == "c"
    assert Nav.place(:memory).chord == "m"
  end

  @tag spec: "ontic.web.shell.req.nav_registry"
  test "places carry every field, and the rail, tab bar and More sheet navigate only to places",
       %{
         conn: conn
       } do
    for place <- Nav.places() do
      assert (Map.keys(place) -- [:remember, :add, :tag, :tabs]) |> Enum.sort() ==
               ~w(children chord count icon key label path phone via)a

      assert place.phone in [:tab, :more, :hidden]
    end

    assert Enum.map(Nav.places(), & &1.key) == [
             :home,
             :threads,
             :projects,
             :workers,
             :prs,
             :artifacts,
             :schedules,
             :tickets,
             :agents,
             :evals,
             :memory,
             :terminals,
             :sessions,
             :instances,
             :usage,
             :look,
             :domains,
             :updates,
             :settings
           ]

    # The rail's dock is the phone's places in the phone's order.
    assert Enum.map(Nav.dock(), & &1.key) ==
             ~w(projects workers prs artifacts schedules tickets agents evals memory)a

    assert Nav.dock() == Enum.filter(Nav.places(), &(&1 in Nav.dock()))

    # A place's path, its children's, or its add row's, such as /projects/new
    # for New project under Projects.
    allowed =
      for place <- Nav.places(),
          rows = Nav.children(place) ++ List.wrap(place[:add]),
          path <- [place.path | Enum.map(rows, & &1.path)],
          do: path

    {:ok, home, _html} = live(conn, ~p"/")
    assert has_element?(home, "#rail #nav-home[href='/']")
    refute has_element?(home, "#rail-places a[href='/look']")
    home |> element("#rail-settings") |> render_click()
    assert has_element?(home, "#rail-settings-sheet #rail-settings-all[href='/settings']")
    refute has_element?(home, "#rail-places a[href='/usage']")

    {:ok, look, _html} = live(conn, ~p"/look")
    assert has_element?(look, "#more-sheet #more-settings[href='/settings']")
    # Each hidden place's link sits in Settings' side nav.
    for %{via: "settings-nav-" <> _ = via, path: path} <- Nav.places(),
        do: assert(has_element?(look, "##{via}[href='#{path}']"))

    refute has_element?(look, "#rail-places #nav-home")

    # Terminals has no icon on the left: the phone's More and Cmd K lead there.
    assert has_element?(look, "#more-sheet #more-terminals[href='/terminals']")
    assert has_element?(look, "#palette-places a[href='/terminals']", "Terminals")
    refute has_element?(look, "#rail a[href='/terminals']")

    for view <- [home, look],
        selector <- ["#rail nav", "#tabbar", "#more-sheet nav"],
        href <- hrefs(view, selector) do
      assert href in allowed, "#{selector} links to #{href}, which is no place"
    end
  end

  @tag spec: [
         "ontic.web.shell.req.active_state",
         "ontic.web.shell.req.current_state",
         "ontic.agents.new_agent_page"
       ]
  test "the active place lights on navigate and on patch, with one aria-current in the rail", %{
    conn: conn
  } do
    current = fn view ->
      view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#rail [aria-current=page]")
    end

    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#nav-home[aria-current=page]")
    assert Enum.count(current.(view)) == 1

    view |> element("#rail-settings") |> render_click()

    {:ok, view, _html} =
      view |> element("#rail-settings-all") |> render_click() |> follow_redirect(conn)

    assert has_element?(view, "#rail-settings[aria-current=page]")

    {:ok, view, _html} =
      view |> element("#settings-nav-look") |> render_click() |> follow_redirect(conn)

    assert has_element?(view, "#rail-settings[aria-current=page]")
    refute has_element?(view, "#nav-home[aria-current]")
    assert Enum.count(current.(view)) == 1

    render_patch(view, ~p"/look?section=agents")
    assert has_element?(view, "#rail-settings[aria-current=page]")
    assert Enum.count(current.(view)) == 1
    assert has_element?(view, "#page-head h1", "Look")

    assert Nav.active(ThreadLive, :home, %{}) == :home
    assert Nav.active(LookLive, :index, %{}) == :look
    assert Nav.active(TicketsLive, :show, %{}) == :tickets
    assert Nav.active(TicketsLive, :new, %{}) == :tickets
    assert Nav.active(PrsLive, :index, %{}) == :prs
    assert Nav.title(PrsLive, :index, %{}) == "Pull requests"
    assert Nav.active(MemoryLive, :index, %{}) == :memory
    assert Nav.title(MemoryLive, :index, %{}) == "Memory"
    assert Nav.crumbs(MemoryLive, :index, %{}) == [%{label: "Memory", path: "/memory"}]
    assert has_element?(view, "#rail-places #nav-memory[href='/memory']")
    assert has_element?(view, "#more-sheet #more-memory[href='/memory']")

    {:ok, mem_view, _html} = live(conn, ~p"/memory")
    assert has_element?(mem_view, "#rail-places #nav-memory[aria-current=page]")

    assert Nav.crumbs(PrsLive, :index, %{}) == [
             %{label: "Pull requests", path: "/prs"}
           ]

    assert Nav.active(ArtifactsLive, :index, %{"item" => "n-1"}) == :artifacts
    assert Nav.title(ArtifactsLive, :index, %{}) == "Artifacts"

    assert Nav.crumbs(ArtifactsLive, :index, %{}) == [
             %{label: "Artifacts", path: "/artifacts"}
           ]

    assert Nav.place(:artifacts).chord == "f"
    assert Enum.at(Nav.dock(), 3).key == :artifacts
    assert has_element?(view, "#rail-places #nav-artifacts[href='/artifacts']")
    assert has_element?(view, "#more-sheet #more-prs + #more-artifacts[href='/artifacts']")

    assert Nav.place(:prs).chord == "r"
    assert has_element?(view, "#rail-places #nav-prs[href='/prs']")
    assert has_element?(view, "#more-sheet #more-prs[href='/prs']")

    assert Nav.title(TicketsLive, :new, %{}) == "New ticket"
    assert Nav.place(:tickets).chord == "b"
    assert has_element?(view, "#more-sheet #more-tickets[href='/tickets']")
    assert Nav.crumbs(ThreadLive, :home, %{}) == []

    crumbs = [
      %{label: "Settings", path: "/settings"},
      %{label: "Look and themes", path: "/look"}
    ]

    assert Nav.crumbs(LookLive, :index, %{}) == crumbs

    assert Shell.nav(LookLive, :index, %{}, 0) == [
             nav_active: :look,
             crumbs: crumbs,
             nav_title: "Look and themes",
             page_title: "Look and themes"
           ]

    assert Shell.nav(ThreadLive, :home, :not_mounted_at_router, 3)[:page_title] ==
             "(3) Home"

    assert Nav.crumbs(AgentLive, :new, %{}) == [
             %{label: "Agents", path: "/agents"},
             %{label: "New agent", path: "/agents/new"}
           ]
  end

  @tag spec: "ontic.web.shell.req.active_state"
  test "Evals lights on its list, on Try a change and on an agent's sweep", %{conn: conn} do
    Ontology.Seeds.run!()

    for path <- [~p"/evals", ~p"/evals/new?agent=triage-pm", ~p"/evals/sweeps/triage-pm"] do
      {:ok, view, _html} = live(conn, path)
      assert has_element?(view, "#rail-places #nav-evals[href='/evals'][aria-current=page]")
      assert has_element?(view, "#more-sheet #more-evals[href='/evals']")
    end
  end

  @tag spec: ["ontic.web.shell.req.active_state", "ontic.web.shell.req.rail"]
  test "an unpinned project's page lights Projects, and an older project manager's thread lights its own row",
       %{conn: conn} do
    Ontology.Seeds.run!()
    [oldest | _] = pms = repo_pms!(7)
    unpinned = Ontic.Projects.Project |> Ontic.Repo.get_by!(lead_agent_id: oldest.id)

    current = fn view ->
      doc = view |> render() |> LazyHTML.from_fragment()

      {doc |> LazyHTML.query("#rail [aria-current=page]") |> LazyHTML.attribute("id"),
       doc |> LazyHTML.query("#rail [data-state=current]") |> LazyHTML.attribute("id")}
    end

    # Only pinned projects sit under Projects.
    assert Enum.map(Nav.project_children(), & &1.key) == ["triage"]

    {:ok, view, _html} = live(conn, ~p"/projects/#{unpinned.slug}")
    assert current.(view) == {["nav-projects"], ["nav-projects"]}
    refute has_element?(view, "#nav-projects-#{unpinned.slug}")

    {:ok, view, _html} = live(conn, ~p"/projects/triage")
    assert current.(view) == {["nav-projects-triage"], ["nav-projects-triage"]}

    # A project manager quiet for three days leaves the inbox, until its
    # thread is open, on a mount or on a patch from another thread.
    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Backdate", fn _change ->
        {:ok,
         Ontic.Repo.update_all(from(a in Ontic.Agents.Agent, where: a.id == ^oldest.id),
           set: [inserted_at: DateTime.add(DateTime.utc_now(), -3, :day)]
         )}
      end)

    {:ok, view, _html} = live(conn, ~p"/chat/triage-pm")
    refute has_element?(view, "#rail-quiet #thread-row-#{oldest.slug}")
    assert has_element?(view, "#rail-quiet #thread-row-#{List.last(pms).slug}")

    render_patch(view, ~p"/chat/#{oldest.slug}")
    assert current.(view) == {["thread-row-#{oldest.slug}"], ["thread-row-#{oldest.slug}"]}

    {:ok, view, _html} = live(conn, ~p"/chat/#{oldest.slug}")
    assert current.(view) == {["thread-row-#{oldest.slug}"], ["thread-row-#{oldest.slug}"]}
  end

  # Chat agents that lead unpinned repo projects, oldest first.
  defp repo_pms!(n) do
    for _ <- 1..n do
      u = System.unique_integer([:positive])

      {:ok, project} =
        Ontic.Projects.create(:owner, %{name: "Repo #{u}", slug: "repo-#{u}", domain: :work})

      {:ok, %{agent: agent}} =
        Ontic.Agents.create(:owner, %{
          slug: "repo-#{u}-pm",
          name: "Repo #{u} PM",
          kind: :chat,
          project_id: project.id,
          harness: :claude,
          model: "opus",
          profile: "work",
          permission: :ask
        })

      {:ok, _} =
        Ontic.Ledger.transact({:system, :test}, "Track a repo", fn _change ->
          {:ok,
           Ontic.Repo.update_all(
             from(p in Ontic.Projects.Project, where: p.id == ^project.id),
             set: [repo_key: "acme/repo-#{u}", rail_pinned: false, lead_agent_id: agent.id]
           )}
        end)

      agent
    end
  end
end
