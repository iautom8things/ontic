defmodule OnticWeb.PaletteTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{ClaudeTranscript, Holds, Ledger, Projects, Repo, Search, ToolsHelpers}
  alias Ontic.Holds.Hold
  alias Ontic.Workers.Worker
  alias OnticWeb.{Nav, PaletteComponents}

  setup :register_and_log_in_owner

  def search(_query, _opts), do: raise("test search error")

  @tag spec: "ontic.web.shell.req.palette"
  test "the palette starts with all places and searches by kind", %{
    conn: conn
  } do
    ToolsHelpers.seed!()
    {:ok, view, _html} = live(conn, ~p"/instances")

    for place <- Nav.places() do
      assert has_element?(view, ~s(#palette [data-palette-row] a[href="#{place.path}"]))
    end

    # The .Palette hook selects a row; the server draws none selected.
    assert has_element?(view, "#palette-places-0[aria-selected=false] [data-palette-key]")
    assert has_element?(view, "#palette-content[phx-hook$='.Palette']")

    assert has_element?(
             view,
             "#palette-actions a[href='/workers?start=worker']",
             "Start a worker"
           )

    assert has_element?(view, "#palette-options a[href='/look']", "Look")
    refute has_element?(view, "#palette-actions", "Change the look")
    assert has_element?(view, "#palette-actions button", "Flip the theme")
    # The browser knows whether the sidebar is away, so both rows are here and one shows.
    for label <- ["Hide sidebar", "Show sidebar"],
        do: assert(has_element?(view, "#palette-actions button", label))

    refute has_element?(view, "[data-request]:not([hidden])")

    search_palette(view, "triag")
    assert has_element?(view, "#palette-projects-0", "Support triage")
    assert has_element?(view, "#palette-agents-0", "Triage PM")
    assert has_element?(view, "#palette-threads-0", "Triage PM")

    search_palette(view, "zzqx")
    assert has_element?(view, "#palette-no-results")
  end

  @tag spec: [
         "ontic.web.shell.req.palette_on_top",
         "ontic.web.shell.req.palette_comeback"
       ]
  test "the palette sits in the browser's top layer and every phone sheet carries Search", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/instances")

    assert has_element?(view, "dialog#palette-top[data-top-layer=palette] #palette")
    assert has_element?(view, "dialog#palette-top #palette-context-layer")
    assert has_element?(view, "#more-sheet #more-sheet-search[aria-controls=palette]")
    refute has_element?(view, "#palette-search")
    assert has_element?(view, "#top-stack #comeback[hidden][phx-hook=Comeback]")
  end

  @tag spec: "ontic.web.shell.req.palette"
  test "a search failure leaves places and actions available", %{conn: conn} do
    conn = put_session(conn, "palette_search", __MODULE__)
    {:ok, view, _html} = live(conn, ~p"/instances")

    search_palette(view, "triage")

    assert has_element?(view, "#page-search[aria-controls=palette]")
    assert has_element?(view, "#palette-cancel[type=button]", "Cancel")
    assert has_element?(view, "#palette-missing", "Part of the search failed")
    assert has_element?(view, "#palette-missing #palette-retry", "Retry")
    assert has_element?(view, "#palette-places-0")
    assert has_element?(view, "#palette-actions a", "Start a worker")
    refute has_element?(view, "[data-request]:not([hidden])")
  end

  @tag spec: "ontic.web.shell.req.palette"
  test "a sign-off in the palette opens its card and decides nothing", %{conn: conn} do
    %{pm: pm, triage: project} = ToolsHelpers.seed!()
    session = ToolsHelpers.session!(pm)

    holds =
      for {n, attrs} <- [
            {901, %{target: "Clear the paper review queue"}},
            {902, %{payload: %{"command" => "Run the cleanup preview"}}}
          ] do
        {:ok, {_change, hold}} =
          Ledger.transact(:owner, "Open a sign-off for the test", fn _change ->
            {:ok,
             Repo.insert!(
               struct!(
                 %Hold{
                   kind: :tool,
                   n: n,
                   ref: Hold.ref(n),
                   class: :delete,
                   tool: "Bash",
                   project_id: project.id,
                   session_id: session.id,
                   agent_id: pm.id
                 },
                 attrs
               )
             )}
          end)

        {hold, hold.target || hold.payload["command"]}
      end

    {:ok, view, _html} = live(conn, ~p"/instances")

    # Hidden until the .Palette hook sees their verb or their words typed.
    for {hold, target} <- holds do
      row = "#palette-review-hold-#{hold.ref}[hidden][data-request*='#{target}']"
      assert has_element?(view, row, "Review request from Triage PM")
      assert has_element?(view, row, target)
    end

    [{hold, _target} | _] = holds

    render_click(view, "palette-review", %{"row" => "hold-no-longer-waiting"})
    assert has_element?(view, "#toast-info", "no longer waiting")

    path = "/?" <> URI.encode_query(item: hold.ref)

    assert {:error, {:live_redirect, %{to: ^path}}} =
             choose(view, "#palette-review-hold-#{hold.ref}", "hold-#{hold.ref}")

    for {hold, _target} <- holds, do: assert(Holds.get(hold.id).status == :pending)
  end

  @tag spec: "ontic.web.shell.req.palette"
  test "a decision and a question that wait are found by their words and open their card", %{
    conn: conn
  } do
    %{pm: pm} = ToolsHelpers.seed!()
    session = ToolsHelpers.session!(pm)

    row = %{
      agent_id: pm.id,
      session_id: session.id,
      project_id: session.project_id,
      turn: 1
    }

    topic = "Restore the deploy key that the runner needs"
    options = [%{"label" => "Yes"}, %{"label" => "No"}]

    {:ok, decision} =
      Holds.open_decision_ask(row, %{topic: topic, question: "Restore it?", options: options})

    asked = [%{"question" => "Which key do we keep?", "options" => options}]
    call = %{tool: "AskUserQuestion", tool_use_id: "t1", questions: asked}
    {:ok, question} = Holds.open_question(row, call, "r1")

    {:ok, view, _html} = live(conn, ~p"/instances")

    decided = "#palette-waiting #palette-review-decision-#{decision.ref}"
    assert has_element?(view, decided <> "[hidden][data-request*='#{topic}']", topic)
    asks = "#palette-waiting #palette-review-question-#{question.ref}"
    assert has_element?(view, asks <> "[hidden]", "Which key do we keep?")
    # Only a sign-off or an ask answers to approve.
    refute has_element?(view, "#palette-waiting [data-verbs]")

    path = "/?" <> URI.encode_query(item: decision.ref)

    assert {:error, {:live_redirect, %{to: ^path}}} =
             choose(view, decided, "decision-#{decision.ref}")

    for hold <- [decision, question], do: assert(Holds.get(hold.id).status == :pending)
  end

  @tag spec: "ontic.web.shell.req.palette"
  test "the requests of a linked machine are listed with it, under any focus",
       %{conn: conn} do
    ToolsHelpers.seed!()
    Ontic.FleetStub.use_stub!()
    Ontic.FleetStub.online!("annex", Ontic.FleetStub.snapshot())

    {:ok, view, _html} = live(conn, ~p"/instances")
    row = "#palette-review-peer-annex--hold-h-8"
    assert has_element?(view, row <> "[data-request*='rm -rf /srv/old-cases annex']", "annex")
    assert has_element?(view, "#palette-review-peer-annex--ask-h-7", "git push origin main")

    assert {:error, {:live_redirect, %{to: "/#object-peer-annex--hold-h-8"}}} =
             choose(view, row, "peer-annex--hold-h-8")

    OnticWeb.DomainFocus.set(:personal)
    {:ok, view, _html} = live(conn, ~p"/instances")
    assert has_element?(view, "[data-request*='annex']")
  end

  @tag spec: [
         "ontic.web.shell.req.chords_and_shortcuts",
         "ontic.web.shell.req.keyboard_actions",
         "ontic.web.shell.req.rows_at_once"
       ]
  test "the shell mounts the keyboard and motion hooks and draws shortcuts from Nav", %{
    conn: conn
  } do
    {:ok, view, html} = live(conn, ~p"/instances")
    doc = LazyHTML.from_fragment(html)

    [keys] = doc |> LazyHTML.query("#shortcut-keys") |> LazyHTML.attribute("data-keys")
    keys = Jason.decode!(keys)

    # The places, then the domain focus (ontic.web.shell.req.domain_switch), each with its link.
    for chord <- Nav.chords() do
      assert keys["go_#{chord.key}"]["key"] == "g " <> chord.chord
      assert has_element?(view, "#shell-keys a[data-go=go_#{chord.key}][href='#{chord.path}']")
    end

    for step <- ~w(next prev 1 2 3 4 5 6 7) do
      assert keys["focus_#{step}"]
      assert has_element?(view, "#shell-keys button[data-go=focus_#{step}]")
    end

    assert has_element?(view, "#shortcuts #shortcuts-change", "Change shortcuts")

    assert has_element?(view, "#shortcuts section h3", "Focus")

    assert has_element?(view, "#shell-keys[phx-hook$='.Keys']")
    # Its rows change place at once, so nothing slides them.
    assert has_element?(view, "#rail-frame:not([phx-hook])")
    assert has_element?(view, "#shortcuts section h3", "Go to")
    assert has_element?(view, "#shortcuts section h3", "Here")
    assert has_element?(view, "#shortcuts dt", "Jump to the message field, or search")
    assert has_element?(view, "#shortcuts dt", "Toggle diff")
    assert has_element?(view, "#shortcuts dt", "Hide or show the sidebar")
    assert has_element?(view, "#shortcuts dt", "Put the draft aside or bring it back")
    assert has_element?(view, "#shortcuts dt", "Toggle inspector")
    assert has_element?(view, "#shortcuts dt", "Jump to a thread in the rail")
    assert has_element?(view, "#shortcuts dt", "Next waiting thread")
    assert has_element?(view, "#shell-import-cli-link[href='/sessions?import=1']")
    assert has_element?(view, "#palette-local-threads[phx-update=ignore]")
    assert has_element?(view, "#palette-actions button", "Import CLI Session...")
    assert has_element?(view, "#shortcuts-default-look[href='/instances?look=default']")

    palette_hook =
      OnticWeb.HookSource.read!("lib/ontic_web/components/palette_components.ex", ".Palette")

    assert palette_hook =~ "filterRailThreads(q, holds)"
    assert palette_hook =~ "data-first"
  end

  @tag spec: "ontic.web.shell.req.row_menus"
  test "a thread that the browser listed itself has its menu, also once its search starts",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    row = %{"row" => "palette-local-thread-0", "label" => "Login fix", "x" => 700, "y" => 180}
    open = &(view |> with_target("#palette-content") |> render_hook("ctx_open", &1))

    open.(Map.put(row, "path", "https://example.com"))
    refute has_element?(view, "#palette-ctx-portal")

    open.(Map.put(row, "path", "/chat/login-fix"))
    assert view |> element("#palette-ctx-portal") |> render() =~ "Open Login fix"
    render_hook(view, "palette-search", %{"q" => "login"})
    assert view |> element("#palette-ctx-portal") |> render() =~ "Copy link"

    render_hook(view, "palette-search", %{"q" => ""})
    refute has_element?(view, "#palette-ctx-portal")
  end

  @tag spec: "ontic.web.shell.req.merged_wording"
  test "the palette calls a merged worker Merged", %{conn: conn} do
    {:ok, _} =
      Ledger.transact(:owner, "Set the worker state for the test", fn _change ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: "bw-9k1",
           title: "Check poller results",
           stage: :merged,
           board: "triage",
           repo: "owner/repo",
           status: :started
         })}
      end)

    assert render_component(PaletteComponents,
             id: "palette-content",
             query: nil,
             pending: [],
             results: %{}
           ) =~
             "Actions"

    {:ok, view, _html} = live(conn, ~p"/instances")
    search_palette(view, "poller")
    assert has_element?(view, "#palette-threads-0 a[href='/chat/bw-9k1']", "Merged")
  end

  @tag spec: "ontic.ontology.req.search_projects_by_repo"
  test "a project matches on its repo key and folder name, and a pinned one wins a tie" do
    folder = Path.join(Ontic.TestTmp.dir!("palette-repos"), "numbat-app")

    {:ok, initiative} =
      Projects.create(:owner, %{name: "Quokka", domain: :personal, kind: :initiative})

    {:ok, repo_project} =
      Projects.create(:owner, %{
        name: "Mobile app",
        domain: :personal,
        repo_key: "acme/quokka",
        workdir: folder,
        rail_pinned: false
      })

    assert %{projects: [%{id: first}, %{id: second}]} = Search.search("quokka", [])
    assert {first, second} == {initiative.id, repo_project.id}
    assert %{projects: [%{id: id}]} = Search.search("numbat-app", [])
    assert id == repo_project.id
  end

  @tag spec: ["ontic.web.shell.req.palette_repos", "ontic.ontology.req.search_unopened_repos"]
  test "a local repo lists under Projects, the exact name first, and opens its preview without writing",
       %{conn: conn} do
    entry = catalog!("acme/kangaroo", "kangaroo", DateTime.utc_now())
    {:ok, _} = Projects.create(:owner, %{name: "Kangaroo board", domain: :personal})

    {:ok, view, _html} = live(conn, ~p"/instances")
    search_palette(view, "kangaroo")

    assert has_element?(view, "#palette-projects-1", "Kangaroo board")
    refute has_element?(view, "#palette-projects-1 [data-domain]")
    assert has_element?(view, "#palette-projects-1 svg[data-kind=project]")

    href = "/projects?" <> URI.encode_query(%{repo: entry.repo_key})
    assert has_element?(view, ~s(#palette-projects-0 a[href="#{href}"]), "kangaroo")
    assert has_element?(view, "#palette-projects-0 [data-domain=personal]")
    assert has_element?(view, "#palette-projects-0 svg[data-kind=ticket]")
    assert has_element?(view, "#palette-projects-0", "Repo")

    before = rows_written()

    {:ok, sheet, _html} =
      view
      |> element("#palette-projects-0 a")
      |> render_click()
      |> follow_redirect(conn, href)

    assert has_element?(sheet, "#repo-sheet #repo-sheet-key", entry.repo_key)
    assert rows_written() == before
  end

  defp catalog!(key, name, at) do
    on_exit(&Ontic.Repos.Catalog.reset!/0)

    entry = %{
      repo_key: key,
      remote_owner: nil,
      basename: name,
      display_name: name,
      path: Path.join(Ontic.TestTmp.dir!("palette-repos"), name),
      alternate_paths: [],
      domain: :personal,
      domain_source: :domain_rule,
      bw_listed?: false,
      has_bw_board?: false,
      last_activity_at: at
    }

    :ok = Ontic.Repos.Catalog.put_for_test(entry)
    entry
  end

  defp rows_written do
    {Repo.aggregate("projects", :count), Repo.aggregate("agents", :count),
     Repo.aggregate("changes", :count)}
  end

  @tag spec: "ontic.web.shell.req.palette"
  test "Skills and MCP servers list 5 catalog matches each, prefix first, and open /instances", %{
    conn: conn
  } do
    skills =
      for name <- ~w(alpha-jira jira-a jira-b jira-c jira-d jira-e jira-f) do
        %{name: name, description: nil, path: "/s/" <> name, manual?: false, link: nil}
      end

    Ontic.HostCatalog.put_for_test(%{
      skills: skills,
      mounts: [%{name: "jira", profiles: nil}, %{name: "slack", profiles: nil}]
    })

    {:ok, view, _html} = live(conn, ~p"/workers")
    search_palette(view, "JIRA")

    assert has_element?(
             view,
             "#palette-skills-0 a[href='/instances?tab=skills&item=jira-a']",
             "jira-a"
           )

    assert has_element?(view, "#palette-skills-4", "jira-e")
    refute has_element?(view, "#palette-skills-5")
    refute has_element?(view, "#palette-options", "alpha-jira")
    assert has_element?(view, "#palette-more-skills[data-expand]")
    view |> element("#palette-more-skills button") |> render_click()
    render_async(view)
    assert has_element?(view, "#palette-skills-5", "jira-f")
    assert has_element?(view, "#palette-skills-6", "alpha-jira")
    refute has_element?(view, "#palette-more-skills")

    assert has_element?(
             view,
             "#palette-mcp-servers-0 a[href='/instances?tab=mcp&item=jira']",
             "jira"
           )

    refute has_element?(view, "#palette-options", "slack")
    assert has_element?(view, "#palette-options [role=group] h3", "MCP servers")
  end

  @tag spec: "ontic.web.shell.req.palette"
  test "a skill and an MCP server that only a linked machine has open that machine", %{conn: conn} do
    skill = %{name: "harbor-notes", description: nil, path: "/s", manual?: false, link: nil}
    Ontic.HostCatalog.put_for_test(%{skills: [skill], mounts: []})
    Ontic.FleetStub.use_stub!()
    has = %{"skills" => ["harbor-notes", "harbor-tides"], "mounts" => ["harbor-crm"]}

    for {name, status, can} <- [
          {"annex", :online, has},
          # An older Ontic, one out of reach and one that is switched off name none.
          {"birch", :online, %{}},
          {"cedar", :offline, has},
          {"elm", :online, has}
        ],
        do:
          Ontic.FleetStub.peer!(name, %{
            status: status,
            enabled: name != "elm",
            snapshot: %{"capabilities" => can}
          })

    {:ok, view, _html} = live(conn, ~p"/workers")
    search_palette(view, "harbor")

    there = "a[href='/instances?tab=machines&item=annex']"
    assert has_element?(view, "#palette-skills-annex-harbor-tides #{there}", "annex")
    assert has_element?(view, "#palette-mcp-servers-annex-harbor-crm #{there}", "annex")

    # What this machine has too is one row, its own.
    assert labels(view, "#palette-group-skills") == ["harbor-notes", "harbor-tides"]
    assert labels(view, "#palette-group-mcp-servers") == ["harbor-crm"]

    line = "Skills and MCP servers on birch and cedar are not listed here."
    assert has_element?(view, "#palette-no-catalog", line)

    {:ok, view, _html} = live(conn, ~p"/instances?tab=machines&item=annex")
    render_async(view)
    assert has_element?(view, "#peer-sheet-skills", "harbor-notes, harbor-tides")
    assert has_element?(view, "#peer-sheet-mounts", "harbor-crm")
  end

  @tag spec: "ontic.web.shell.req.palette_streaming"
  test "more sessions fetches beyond twelve and a new query resets the group", %{conn: conn} do
    seeded = ToolsHelpers.seed!()
    for _ <- 1..14, do: ToolsHelpers.session!(seeded.pm, %{status: :ended, end_reason: :idle})
    {:ok, view, _} = live(conn, ~p"/instances")
    search_palette(view, "Triage PM")
    view |> element("#palette-show-all-sessions button") |> render_click()
    refute has_element?(view, "#palette-sessions-12")
    view |> element("#palette-more-sessions button") |> render_click()
    render_async(view)
    assert has_element?(view, "#palette-sessions-13")
    assert has_element?(view, "#palette-query[value='Triage PM']")
    refute has_element?(view, "#palette-more-sessions")
    search_palette(view, "Triage")
    refute has_element?(view, "#palette-sessions-5")
  end

  @tag spec: "ontic.web.shell.req.palette_ranking"
  test "an exact name leads whatever its machine, and boards that fail are one line with no id",
       %{
         conn: conn
       } do
    ToolsHelpers.seed!()
    Ontic.FleetStub.use_stub!()
    snapshot = Ontic.FleetStub.snapshot()

    agents = [
      %{"slug" => "far", "name" => "Triage", "presence" => "idle"},
      %{"slug" => "farther", "name" => "Old triage notes", "presence" => "idle"}
    ]

    Ontic.FleetStub.peer!("annex", %{
      status: :online,
      snapshot: %{snapshot | "agents" => agents},
      last_seen_at: DateTime.utc_now()
    })

    {:ok, view, _html} = live(conn, ~p"/instances")
    search_palette(view, "triage")

    doc = view |> element("#palette-group-threads") |> render() |> LazyHTML.from_fragment()
    labels = doc |> LazyHTML.query("[data-palette-row]") |> LazyHTML.attribute("data-label")
    assert ["Triage", "Triage PM" | _] = labels
    assert List.last(labels) == "Old triage notes"

    assert has_element?(
             view,
             "#palette-group-threads a[href='/instances/annex/chat/far']",
             "annex"
           )

    boards =
      for name <- ["0f3a9c21", "Garden", "Orchard", "Kiln"],
          do: %{name: name, slug: name, path: "/b/" <> name}

    html =
      render_component(&PaletteComponents.render/1,
        id: "palette-content",
        query: "x",
        ctx: nil,
        myself: nil,
        expanded: MapSet.new(),
        pending: [],
        results: %{names: {[{"Tickets", []}], boards}}
      )

    doc = LazyHTML.from_fragment(html)
    line = doc |> LazyHTML.query("#palette-missing > span") |> LazyHTML.text()
    assert line == "Tickets from Garden, Orchard and 2 more could not be read."
    refute html =~ "0f3a9c21"
  end

  @tag spec: ["ontic.web.shell.req.palette_pull_requests", "ontic.web.shell.req.palette_preview"]
  test "a pull request is found by its number, title or branch, here and on a linked machine",
       %{conn: conn} do
    on_exit(fn -> OnticWeb.DomainFocus.set(:all) end)
    now = DateTime.utc_now()

    watch = fn number, attrs ->
      Repo.insert!(
        struct!(
          %Ontic.PrWatcher.Watch{
            repo_slug: "northwind/cedar",
            pr_number: number,
            domain: :work,
            target_kind: :agent,
            target_ref: Ecto.UUID.generate(),
            state_changed_at: now,
            expires_at: DateTime.add(now, 7, :day)
          },
          attrs
        )
      )
    end

    open =
      watch.(412,
        checks_state: :failure,
        review_state: :changes_requested,
        mergeable: :conflicting,
        details: %{"title" => "Retry the kiln", "head_ref" => "fix/oven-door"}
      )

    watch.(412, status: :stopped, target_ref: Ecto.UUID.generate())
    merged = watch.(4120, status: :merged, details: %{"title" => "Close step 412"})
    home = watch.(77, domain: :personal, details: %{"title" => "Paint the shed"})

    Ontic.FleetStub.use_stub!()

    far = %{"id" => "pw-1", "repo_slug" => "northwind/birch", "pr_number" => 412}

    Ontic.FleetStub.peer!("annex", %{
      status: :online,
      snapshot: Map.put(Ontic.FleetStub.snapshot(), "pr_watches", [far]),
      last_seen_at: now
    })

    {:ok, view, _html} = live(conn, ~p"/instances")
    group = "#palette-group-pull-requests"

    for query <- ["#412", "412"] do
      search_palette(view, query)

      assert ["Retry the kiln", "northwind/birch #412", "Close step 412"] -- labels(view, group) ==
               []

      assert List.last(labels(view, group)) == "Close step 412"
    end

    assert has_element?(view, ~s(#{group} a[href="/prs?item=#{open.id}"]), "northwind/cedar #412")
    assert has_element?(view, ~s(#{group} a[href="/prs?item=annex--pw-1"]), "annex")

    # Before it is opened it says what its watch knows.
    preview = fn text -> has_element?(view, "#{group} [data-preview]", text) end

    for text <- ["fix/oven-door", "Checks failed", "Changes requested", "Has conflicts"],
        do: assert(preview.(text))

    assert has_element?(
             view,
             ~s(#{group} [data-preview] a[href="/prs?item=#{open.id}"]),
             "Open #412"
           )

    assert preview.("Linked, annex") and preview.("Watched by Somebody on annex")

    # /prs lists an ended one for a week, its filter for ended ones as long as it is known.
    ended =
      "/prs?" <> URI.encode_query(state: "ended", q: "northwind/cedar #4120", item: merged.id)

    assert has_element?(view, ~s(#{group} a[href="#{ended}"]), "Merged")

    for query <- ["kiln", "oven"] do
      search_palette(view, query)
      assert labels(view, group) == ["Retry the kiln"]
    end

    # The focus hides one of the other domain, and says that there is one.
    OnticWeb.DomainFocus.set(:work)
    {:ok, view, _html} = live(conn, ~p"/instances")
    search_palette(view, "shed")
    refute has_element?(view, group)
    assert has_element?(view, "#palette-scope-switch", "1 more in Personal")

    # Opened from Search all, it shows on /prs under that focus too.
    {:ok, prs, _html} = live(conn, "/prs?item=#{home.id}")
    render_async(prs)
    assert has_element?(prs, "#pr-row-#{home.id}")
    {:ok, prs, _html} = live(conn, ~p"/prs")
    render_async(prs)
    refute has_element?(prs, "#pr-row-#{home.id}")
  end

  @tag spec: "ontic.attention.bw_index_snapshot"
  test "a ticket on a project's own board names the project, not its id", %{conn: conn} do
    {:ok, project} = Projects.create(:owner, %{name: "Quokka", domain: :personal})
    path = Ontic.Bw.Links.companion(project.id)

    {:ok, _} =
      Ledger.transact(:owner, "Add a board for the test", fn _change ->
        {:ok, Repo.insert!(%Ontic.Bw.Board{path: path, domain: :personal})}
      end)

    board = Enum.find(Ontic.Bw.Boards.entries(), &(&1.path == path))
    ticket = %{"id" => "quo-1", "title" => "Rotate the deploy key", "status" => "open"}
    Ontic.Bw.Store.put_for_test(board, [ticket])

    {:ok, view, _html} = live(conn, ~p"/instances")
    search_palette(view, "rotate")

    row = view |> element("#palette-tickets-0") |> render() |> LazyHTML.from_fragment()
    assert LazyHTML.text(row) =~ "Quokka"
    refute LazyHTML.text(row) =~ project.id

    # The id's parts, a label and the start of a word count, the inside of one does not.
    others = [
      %{
        "id" => "quo-7q2",
        "title" => "Deploys on Sunday",
        "status" => "open",
        "labels" => ["harbour"]
      },
      %{"id" => "quo-9", "title" => "Redeploy", "status" => "open"}
    ]

    Ontic.Bw.Store.put_for_test(board, [ticket | others])
    ids = fn q -> for {_board, t} <- Search.search(q, only: [:tickets]).tickets, do: t["id"] end

    assert ids.("deploy") == ["quo-1", "quo-7q2"]
    assert ids.("7q2") == ["quo-7q2"]
    assert ids.("sunday harb") == ["quo-7q2"]
    assert ids.("rotate sunday") == []
    assert Enum.sort(ids.("quo")) == ["quo-1", "quo-7q2", "quo-9"]
  end

  @tag spec: "ontic.web.shell.req.palette_ranking"
  test "workers that ended a day ago or more come last with a readable name, unless named exactly",
       %{conn: conn} do
    seeded = ToolsHelpers.seed!()
    now = DateTime.utc_now()
    long_ago = DateTime.add(now, -20, :day)

    worker = fn ref, title, at ->
      {:ok, _} =
        Ledger.transact(:owner, "Add a worker for the test", fn _change ->
          {:ok,
           Repo.insert!(%Worker{
             ticket_ref: ref,
             title: title,
             board: "triage",
             repo: "owner/repo",
             status: :started,
             worktree: "/w/" <> ref,
             started_at: at
           })}
        end)
    end

    worker.("adhoc-kiln-check-3f2a", nil, long_ago)
    worker.("kln-1", "Kiln", long_ago)
    worker.("kln-2", "Kiln door", long_ago)
    worker.("kln-3", "Kiln lamp", now)
    # Started long ago, and its session is still open.
    worker.("kln-4", "Kiln fan", long_ago)
    ToolsHelpers.session!(seeded.pm, %{kind: :worker, ticket_ref: "kln-4", status: :idle})
    {:ok, _} = Ontic.Threads.create_standalone(%{title: "Clean the kiln"})

    Ontic.FleetStub.use_stub!()

    far = fn ref, title, state, at ->
      %{"ref" => ref, "title" => title, "state" => state, "at" => DateTime.to_iso8601(at)}
    end

    old = for n <- 1..6, do: far.("far-#{n}", "Kiln far #{n}", "merged", long_ago)
    live = far.("far-9", "Heat the kiln", "running", long_ago)

    Ontic.FleetStub.peer!("annex", %{
      status: :online,
      snapshot: %{Ontic.FleetStub.snapshot() | "workers" => old ++ [live]},
      last_seen_at: now
    })

    {:ok, view, _html} = live(conn, ~p"/instances")
    search_palette(view, "kiln")

    first = labels(view, "#palette-group-threads")
    last = labels(view, "#palette-group-finished-workers")

    assert hd(first) == "Kiln"

    assert Enum.sort(first) ==
             ["Clean the kiln", "Heat the kiln", "Kiln", "Kiln fan", "Kiln lamp"]

    assert "Kiln check" in last and "Kiln door" in last and "Kiln far 1" in last
    assert has_element?(view, "#palette-group-threads [data-worktree='kln-3']")
    refute has_element?(view, "#palette-options [data-worktree='kln-2']")
  end

  @tag spec: [
         "ontic.ontology.req.search_whole_words",
         "ontic.web.shell.req.palette_ranking",
         "ontic.web.shell.req.palette_streaming"
       ]
  test "a word finds no part of another, and a message with it comes before old workers",
       %{conn: conn} do
    seeded = ToolsHelpers.seed!()
    now = DateTime.utc_now()
    long_ago = DateTime.add(now, -20, :day)

    {:ok, _} =
      Ledger.transact(:owner, "Add workers for the test", fn _change ->
        for title <- ["Back up the shelf", "Back door", "Backstops of the wall"] do
          Repo.insert!(%Worker{
            ticket_ref: title |> String.downcase() |> String.replace(" ", "-"),
            title: title,
            board: "triage",
            repo: "owner/repo",
            status: :started,
            started_at: long_ago,
            stopped_at: long_ago
          })
        end

        {:ok, :added}
      end)

    for title <- ["Card reader installed", "Stale prices"],
        do: {:ok, _} = Ontic.Threads.create_standalone(%{title: title})

    {:ok, node} =
      Ontic.Ontology.create_node(:owner, %{
        kind: :decision,
        name: "Night import",
        project_id: seeded.triage.id
      })

    {:ok, _} =
      Ontic.Ontology.assert(:owner, %{
        subject_id: node.id,
        predicate: "note",
        value: "nothing is paid twice",
        project_id: seeded.triage.id
      })

    said = "A backstop runs at ten and sends it again."
    at = DateTime.to_iso8601(now)

    {id, pointer} =
      ClaudeTranscript.write!([
        ClaudeTranscript.prompt("What catches a lost payment?", at),
        ClaudeTranscript.said("m-1", said, at)
      ])

    ToolsHelpers.session!(seeded.pm, %{
      harness: :claude,
      status: :ended,
      harness_session_id: id,
      pointer: pointer,
      started_at: now
    })

    {:ok, view, _html} = live(conn, ~p"/instances")

    for q <- ["stalled", "zzqxv nothing"] do
      search_palette(view, q)
      assert {q, labels(view, "#palette-options section[id^='palette-group-']")} == {q, []}
      assert has_element?(view, "#palette-no-results")
    end

    search_palette(view, "backstop")

    assert labels(view, "#palette-options section[id^='palette-group-']") ==
             ["Triage PM", "Backstops of the wall"]

    assert has_element?(view, "#palette-messages-0 mark", "backstop")
    assert has_element?(view, "#palette-group-finished-workers h3", "Finished workers")
  end

  defp labels(view, groups) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(groups <> " [data-palette-row]")
    |> LazyHTML.attribute("data-label")
  end

  # The browser pushes the event itself, once the sheet has closed.
  defp choose(view, row, id) do
    assert has_element?(view, "#{row} button[phx-click*='palette-review'][phx-click*='#{id}']")
    render_click(view, "palette-review", %{"row" => id})
  end

  defp search_palette(view, query) do
    view |> form("#palette-form", %{"q" => query}) |> render_change()
    render_async(view)
    render(view)
  end
end
