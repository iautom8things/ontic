defmodule OnticWeb.AgentLiveTest do
  # The agent pages: /agents with its groups, /agents/new, and an agent page's
  # saves, Restore, diffs, permission picker and Runs on grid, all through
  # Ontic.Agents and Ontic.Domains.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Domains, Ontology, Projects, Repo, Threads}
  alias Ontic.Agents.Version
  alias Ontic.Domains.ProfileDomain
  alias Ontic.Evals.Layers
  alias Ontic.Ledger.Change
  alias OnticWeb.{AgentComponents, AgentLive, Glyphs}
  alias OnticWeb.AgentLive.Diff

  setup :register_and_log_in_owner

  defp seed(_context) do
    Ontology.Seeds.run!()
    :ok
  end

  @tag spec: "ontic.web.shell.req.domains_page"
  test "a local read follows the running profile and saves alongside mcpd", %{conn: conn} do
    pm = fresh_pm!()
    version = current(pm.slug)
    domain = Domains.domain_of({version.harness, version.profile})
    other = if domain == :work, do: :personal, else: :work

    mount = %{
      transport: {:stdio, "/opt/bin/driver", []},
      reads: %{"inspect" => %{}, "send" => %{}},
      writes: ["send"]
    }

    Ontic.TestEnv.put(Ontic.Mcp.Mounts, %{
      {domain, "driver"} => mount,
      {domain, "web"} => %{mount | transport: {:http, "http://localhost:8123/mcp"}},
      {other, "hidden"} => mount
    })

    {:ok, domains, _} = live(conn, ~p"/domains")
    assert has_element?(domains, "#local-#{domain}", "driver")
    {:ok, view, _} = live(conn, ~p"/agents/#{pm.slug}")
    render_async(view)
    assert has_element?(view, "#mount-local-web_inspect")
    refute has_element?(view, "#mount-local-hidden_inspect")
    refute has_element?(view, "#mount-local-driver_send")
    render_click(view, "toggle_tool", %{"grant" => "unknown.unlisted"})
    render_click(view, "toggle_tool", %{"grant" => "local.*"})
    assert current(pm.slug).tools == version.tools
    view |> element("#mount-local-driver_inspect") |> render_click()
    saved = current(pm.slug)
    assert saved.mcpd_mounts == version.mcpd_mounts
    ctx = %{scope: {:agent, domain}, session: %{kind: :chat}, version: saved}
    assert [%{"name" => "local_driver_inspect"}] = Ontic.Mcp.Mounts.list(ctx)
    view |> element("#mount-local-driver_inspect") |> render_click()
    assert current(pm.slug).tools == version.tools
  end

  @tag spec: "ontic.agents.sent_layers"
  test "an agent's page shows what its last session was sent and what changed", %{conn: conn} do
    Ontic.TestEnv.put(:save_sent_layers, true)
    pm = fresh_pm!()
    {:ok, view, _} = live(conn, ~p"/agents/#{pm.slug}")
    render_async(view)
    refute has_element?(view, "#sent")

    for {text, minutes} <- [{"First text.", 5}, {"Second text.", 1}] do
      session =
        Ontic.ToolsHelpers.session!(pm, %{
          started_at: DateTime.add(DateTime.utc_now(), -minutes, :minute)
        })

      layers =
        for {name, text} <- [agent: text, house_lines: "One line.", context: "Said in private."],
            do: Layers.layer(name, text)

      Layers.Sent.save(session.id, 1, layers)
      tools = [%{"name" => "recall", "description" => "Ask the memory."}]
      Layers.Sent.save(session.id, 1, Layers.Sent.tools(tools))
    end

    # A run of an experiment on this agent is no session of its own.
    trial = Ontic.ToolsHelpers.session!(pm, %{kind: :eval})
    layers = for name <- [:agent, :house_lines], do: Layers.layer(name, "Text on trial.")
    Layers.Sent.save(trial.id, 1, layers)

    {:ok, view, _} = live(conn, ~p"/agents/#{pm.slug}")
    render_async(view)
    assert has_element?(view, "#sent-agent", "Second text.")
    assert has_element?(view, "#sent-agent-diff [data-diff=removed]", "First text.")
    assert has_element?(view, "#sent-tools", "recall: Ask the memory.")
    refute has_element?(view, "#sent-tools-diff")
    refute has_element?(view, "#sent-house_lines-diff")
    assert has_element?(view, "#sent-context")
    refute render(view) =~ "Said in private."
  end

  defp current(slug), do: Agents.current_version(Agents.get(slug))

  defp agent_env do
    {:ok, project} =
      Projects.create(:owner, %{name: "Agent env al", slug: "agent-env-al", domain: :personal})

    project
  end

  defp fresh_pm! do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Work al #{u}", slug: "al-#{u}", domain: :work})

    pm_v = Agents.current_version(Agents.get("triage-pm"))

    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: "al-pm-#{u}",
        name: "Triage PM",
        kind: :chat,
        project_id: project.id,
        harness: pm_v.harness,
        model: pm_v.model,
        profile: pm_v.profile,
        permission: pm_v.permission,
        tools: pm_v.tools
      })

    pm
  end

  defp create!(slug, attrs) do
    defaults = %{
      slug: slug,
      name: String.capitalize(slug),
      kind: :chat,
      harness: :claude,
      model: "opus",
      profile: "personal",
      permission: :ask
    }

    {:ok, %{agent: agent}} = Agents.create(:owner, Map.merge(defaults, attrs))
    agent
  end

  defp ids(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("id")
  end

  # The crumbs as they read: "Agents / New agent".
  defp crumbs(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#crumbs a, #crumbs [aria-current=page]")
    |> Enum.map_join(" / ", &String.trim(LazyHTML.text(&1)))
  end

  defp saved_text(view) do
    [saved] =
      view
      |> element("#instructions-input")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("data-saved")

    saved
  end

  defp rows do
    %{
      projects: Repo.aggregate(Ontic.Projects.Project, :count),
      agents: Repo.aggregate(Ontic.Agents.Agent, :count),
      changes: Repo.aggregate(Change, :count)
    }
  end

  defp new_project(view, attrs) do
    view
    |> form("#new-agent-form", agent: %{project_id: "__new__"})
    |> render_change()

    view
    |> form("#new-agent-form", agent: Map.put(attrs, :project_id, "__new__"))
    |> render_change()
  end

  defp text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  describe "/agents" do
    setup :seed

    @tag spec: "ontic.agents.list_groups"
    test "lists chat agents, then Templates with the worker and the extractor, none linking to a thread",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/agents")

      assert ids(view, "#agents-page section") == ["agents-chat", "agents-templates"]

      assert ids(view, "#agents-chat [id^=agent-row-]") ==
               ["agent-row-chief-of-staff", "agent-row-triage-pm", "agent-row-operator"]

      assert ids(view, "#agents-templates [id^=agent-row-]") ==
               [
                 "agent-row-worker",
                 "agent-row-helper",
                 "agent-row-project-manager",
                 "agent-row-backfill-extractor"
               ]

      for slug <- ~w(chief-of-staff triage-pm worker helper project-manager backfill-extractor) do
        assert has_element?(view, "#agent-row-#{slug}[href='/agents/#{slug}']")
      end

      refute has_element?(view, "#agents-templates a[href^='/chat/']")
      assert has_element?(view, "#new-agent[href='/agents/new']")

      # The neutral tiles say a template has no icon; no note explains it.
      refute has_element?(view, "#agents-templates p")

      # Chat rows carry the icon the rail draws; templates take none.
      picks = AgentComponents.picks(Agents.list())
      chief = Agents.get("chief-of-staff")
      assert picks[chief.id] == Glyphs.pick("chief", [])
      assert has_element?(view, "#agent-row-chief-of-staff svg[data-shape=cloud]")
      refute Map.has_key?(picks, Agents.get("worker").id)
      refute Map.has_key?(picks, Agents.get("project-manager").id)
    end

    @tag spec: "ontic.agents.seed_project_manager_template"
    test "/agents/project-manager lists its placeholders and refuses an unknown placeholder by name",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/agents/project-manager")
      render_async(view)

      assert crumbs(view) == "Agents / PM"
      assert has_element?(view, "#instructions", "{{project}}")
      assert has_element?(view, "#instructions", "{{owner}}")
      assert has_element?(view, "#instructions", "{{review_label}}")

      before_version = Agents.get("project-manager").version
      bad = "Manage {{project}} on {{host}} for {{owner}}."

      view |> form("#instructions-form", instructions: bad) |> render_submit()

      assert has_element?(view, "#instructions #agent-refusal", "{{host}}")
      assert Agents.get("project-manager").version == before_version
      assert view |> element("#instructions-input") |> render() =~ "{{host}}"
    end
  end

  @tag spec: "ontic.web.shell.req.pick_stored"
  test "a chat agent stores its pick when created, every icon reads it, and later agents never move it",
       %{conn: conn} do
    Ontology.Seeds.run!()

    stored = fn slug ->
      agent = Agents.get(slug)
      {agent.icon_shape, agent.icon_hue}
    end

    assert stored.("chief-of-staff") == {"cloud", "teal"}
    assert stored.("triage-pm") == {"dome", "navy"}
    assert stored.("worker") == {nil, nil}
    assert stored.("backfill-extractor") == {nil, nil}

    scout = create!("scout", %{})
    others = Enum.reject(Agents.list(), &(&1.id == scout.id))
    assert Ontic.Agents.Icon.stored(scout) == Ontic.Agents.Icon.next("scout", others)
    refute {scout.icon_shape, scout.icon_hue} in [{"cloud", "teal"}, {"dome", "navy"}]
    assert stored.("chief-of-staff") == {"cloud", "teal"}

    # Every icon reads the stored pair, whatever a fresh walk would pick now.
    {:ok, _} =
      Ontic.Ledger.transact({:system, :seeds}, "Moved the Triage PM's icon", fn _change ->
        {:ok,
         Repo.update_all(from(a in Ontic.Agents.Agent, where: a.slug == "triage-pm"),
           set: [icon_shape: "ring", icon_hue: "ochre"]
         )}
      end)

    assert AgentComponents.picks(Agents.list())[Agents.get("triage-pm").id] ==
             %{shape: 8, hue: 0, dup: false}

    {:ok, view, _html} = live(conn, ~p"/agents")
    assert has_element?(view, "#agent-row-triage-pm svg[data-shape=ring][data-hue='1']")
    assert has_element?(view, "#agent-row-chief-of-staff svg[data-shape=cloud]")
  end

  describe "/agents/new" do
    setup :seed

    @tag spec: ["ontic.agents.new_agent_page", "ontic.web.shell.req.placement"]
    test "#new-agent opens the form, and Create agent writes v1 and opens the agent's page",
         %{conn: conn} do
      project = agent_env()
      {:ok, index, _html} = live(conn, ~p"/agents")

      {:ok, view, _html} =
        index |> element("#new-agent") |> render_click() |> follow_redirect(conn, ~p"/agents/new")

      assert crumbs(view) == "Agents / New agent"
      assert has_element?(view, "#nav-agents[aria-current=page]")
      assert has_element?(view, "#runs-on #harness-grid")
      assert has_element?(view, "#permission-picker")
      assert has_element?(view, "#permission-run_free[aria-checked=true]")

      # The toasts stand above the sticky save bar, never over Create agent.
      assert has_element?(view, "#new-agent-bar[data-band=bottom] #create-agent")
      assert has_element?(view, "#toasts[data-dock=save_bar][phx-hook$=DockStack]")

      view
      |> form("#new-agent-form", agent: %{name: "Release manager", project_id: project.id})
      |> render_change()

      view |> element("#harness-claude") |> render_click()
      view |> element("#pick-claude-personal") |> render_click()

      {:ok, page, _html} =
        view
        |> form("#new-agent-form")
        |> render_submit()
        |> follow_redirect(conn, ~p"/agents/release-manager")

      assert crumbs(page) == "Agents / Release manager"
      assert has_element?(page, "#nav-agents[aria-current=page]")
      assert has_element?(page, "#toast-info", "Created ")

      agent = Agents.get(AgentLive.slugify("Release manager"))
      assert agent.project_id == project.id

      assert [%Version{n: 1, harness: :claude, profile: "personal", permission: :run_free}] =
               Agents.versions(agent)
    end
  end

  describe "/agents/new with a new project" do
    setup :seed

    @tag spec: "ontic.agents.new_agent_inline_project"
    test "one submit makes the project, the agent and the lead",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/agents/new")

      assert has_element?(
               view,
               "#agent-project-menu [data-value=__new__]",
               "+ Create a new project"
             )

      refute has_element?(view, "#agent-new-project")

      new_project(view, %{
        name: "Vendor lead",
        new_project_name: "Vendor desk",
        new_project_domain: "work"
      })

      assert has_element?(view, "#agent-new-project-lead[checked]")

      assert text(view, "#agent-new-project-domain-note") ==
               "Starts on a work profile by default. Any profile can run it."

      view |> element("#harness-claude") |> render_click()
      refute has_element?(view, "#pick-claude-work[disabled]")
      view |> element("#pick-claude-work") |> render_click()

      {:ok, page, _html} =
        view
        |> form("#new-agent-form")
        |> render_submit()
        |> follow_redirect(conn, ~p"/agents/vendor-lead")

      project = Projects.get_by_slug("vendor-desk", as: :owner)
      agent = Agents.get("vendor-lead")
      assert %{domain: :work, name: "Vendor desk"} = project
      assert agent.project_id == project.id
      assert project.lead_agent_id == agent.id
      assert %Version{profile: "work"} = current("vendor-lead")

      assert has_element?(
               page,
               "#toast-info",
               "Created Vendor desk with Vendor lead as its PM."
             )
    end

    @tag spec: "ontic.agents.new_agent_inline_project"
    test "a new project whose PM the new agent is not gets its own", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/agents/new")

      new_project(view, %{
        name: "Vendor helper",
        new_project_name: "Vendor desk",
        new_project_domain: "work",
        make_lead: "false"
      })

      {:ok, page, _html} =
        view
        |> form("#new-agent-form")
        |> render_submit()
        |> follow_redirect(conn, ~p"/agents/vendor-helper")

      project = Projects.get_by_slug("vendor-desk", as: :owner)
      pm = Ontic.Repo.get!(Ontic.Agents.Agent, project.lead_agent_id)
      assert pm.name == "Vendor desk PM"
      assert has_element?(page, "#toast-info", "Vendor desk PM is its PM.")
    end

    @tag spec: "ontic.agents.new_agent_inline_project"
    test "a personal project takes a work profile, and a taken or blank name refuses before any write",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/agents/new")

      new_project(view, %{
        name: "Home lead",
        new_project_name: "Home lab",
        new_project_domain: "personal"
      })

      assert text(view, "#agent-new-project-domain-note") ==
               "Starts on a personal profile by default. Any profile can run it."

      view |> element("#harness-claude") |> render_click()
      view |> element("#pick-claude-work") |> render_click()
      assert has_element?(view, "#create-agent:not([disabled])")
      before = rows()

      # Support triage lives at /projects/triage.
      new_project(view, %{new_project_name: "Triage"})

      assert has_element?(
               view,
               "#agent-new-project",
               "Support triage already uses /projects/triage. Pick another name."
             )

      render_submit(view, "create", %{"agent" => %{}})
      assert rows() == before

      new_project(view, %{new_project_name: "  "})
      render_submit(view, "create", %{"agent" => %{}})
      assert has_element?(view, "#agent-new-project", "Name the new project.")
      assert rows() == before
    end
  end

  describe "an agent page" do
    setup :seed

    @tag spec: "ontic.agents.stale_save_refused"
    test "a stale save keeps the edit and offers Reload; a fresh save reads Saved as vN.", %{
      conn: conn
    } do
      pm = fresh_pm!()
      {:ok, view, _html} = live(conn, ~p"/agents/#{pm.slug}")
      render_async(view)

      # Another writer saves v2 while the page still holds v1.
      {:ok, _} = Agents.update(:owner, pm.slug, %{model: "sonnet"}, 1)

      edit = "Cite every claim.\nReport after."
      view |> form("#instructions-form", instructions: edit) |> render_submit()

      assert Agents.get(pm.slug).version == 2

      assert text(view, "#agent-refusal-text") ==
               "Your change did not save. This agent became v2 while the page was open. Reload"

      assert view |> element("#instructions-input") |> render() =~ "Cite every claim."

      view |> element("#agent-reload") |> render_click()
      refute has_element?(view, "#agent-refusal")
      assert view |> element("#instructions-input") |> render() =~ "Cite every claim."

      view |> form("#instructions-form", instructions: edit) |> render_submit()
      assert has_element?(view, "#toast-info", "Saved as v3.")
      assert %Version{n: 3, instructions: ^edit, model: "sonnet"} = current(pm.slug)

      view |> form("#model-form", model: "haiku") |> render_change()
      assert has_element?(view, "#toast-info", "Saved as v4.")
      assert %Version{n: 4, model: "haiku"} = current(pm.slug)
    end

    @tag spec: "ontic.agents.restore_copies_old_version"
    test "Restore writes a new version copied from the old one and keeps every version", %{
      conn: conn
    } do
      create!("scout", %{})
      {:ok, _} = Agents.update(:owner, "scout", %{model: "sonnet"}, 1)
      {:ok, _} = Agents.update(:owner, "scout", %{permission: :run_free}, 2)
      before = Agents.versions(Agents.get("scout"))

      {:ok, view, _html} = live(conn, ~p"/agents/scout")
      render_async(view)
      {:ok, other_tab, _html} = live(conn, ~p"/agents/scout")
      render_async(other_tab)

      view |> element("#restore-1") |> render_click()
      assert has_element?(view, "#toast-info", "Restored v1 as v4.")

      [v4 | rest] = Agents.versions(Agents.get("scout"))
      assert v4.n == 4
      assert Version.definition(v4) == Version.definition(List.last(before))
      assert rest == before
      assert ids(view, "#versions > li") == ~w(version-4 version-3 version-2 version-1)

      other_tab |> element("#restore-2") |> render_click()

      assert text(other_tab, "#agent-refusal-text") ==
               "Your change did not save. This agent became v4 while the page was open. Reload"

      assert Agents.get("scout").version == 4
    end

    @tag spec: ["ontic.agents.version_diffs", "ontic.web.shell.req.meaning_first"]
    test "versions list newest first, each with who made it and its removed then added lines",
         %{conn: conn} do
      create!("scout", %{instructions: "Cite facts.\nReport after."})

      {:ok, _} =
        Agents.update(:owner, "scout", %{instructions: "Cite facts.\nAsk before deleting."}, 1)

      {:ok, view, _html} = live(conn, ~p"/agents/scout")
      render_async(view)

      assert ids(view, "#versions > li") == ["version-2", "version-1"]

      refute has_element?(view, "#version-2-diff")
      view |> element("#version-2-toggle") |> render_click()
      assert has_element?(view, "#version-2-toggle[aria-expanded=true]")

      diff =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#version-2-diff [data-diff]")
        |> Enum.map(&{hd(LazyHTML.attribute(&1, "data-diff")), LazyHTML.text(&1)})

      assert [{"removed", removed}, {"added", added}] = diff
      [v2, v1] = Agents.versions(Agents.get("scout"))

      assert Diff.diff(v1, v2) == [
               {:removed, "Report after."},
               {:added, "Ask before deleting."}
             ]

      assert removed =~ "Report after."
      assert added =~ "Ask before deleting."
      refute Enum.any?(diff, fn {_kind, line} -> line =~ "Cite facts." end)

      # The first version is a plain Created entry, not the whole definition
      # as added lines.
      assert has_element?(view, "#version-1", "Created")
      refute has_element?(view, "#version-1-diff")

      assert text(view, "#version-2-who") == "You"
      assert has_element?(view, "#version-2 #version-current")
      assert has_element?(view, "#restore-1")
      refute has_element?(view, "#restore-2")
    end

    @tag spec: "ontic.agents.permission_picker"
    test "a native harness change keeps the permission, and a restore of Run free asks", %{
      conn: conn
    } do
      Ontic.TestEnv.put(Ontic.Instances.Config,
        seed_set: :starter,
        enabled_harnesses: [:codex, :claude]
      )

      Ontic.TestEnv.put(Ontic.Runtime.Profiles, check_installed: true)

      Ontic.HostCatalog.put_for_test(%{profiles: %{claude: ["default"], codex: ["default"]}})

      {:ok, project} = Projects.create(:owner, %{name: "Native work", domain: :work})

      agent =
        create!("native-move", %{
          project_id: project.id,
          harness: :codex,
          model: "gpt-6.3-astra",
          profile: "default"
        })

      {:ok, view, _} = live(conn, ~p"/agents/native-move")
      render_async(view)
      view |> element("#harness-claude") |> render_click()
      view |> element("#pick-claude-default") |> render_click()
      assert %Version{n: 2, harness: :claude, permission: :ask} = current(agent.slug)
      view |> element("#permission-run_free") |> render_click()
      assert %Version{n: 3, harness: :claude, permission: :run_free} = current(agent.slug)

      view |> element("#harness-codex") |> render_click()
      view |> element("#pick-codex-default") |> render_click()
      assert %Version{n: 4, harness: :codex, permission: :run_free} = free = current(agent.slug)
      view |> element("#permission-ask") |> render_click()
      assert %Version{n: 5, harness: :codex, permission: :ask} = current(agent.slug)

      view |> element("#restore-4") |> render_click()
      assert has_element?(view, "#toast-info", "Restored v4 as v6.")
      assert %Version{n: 6} = restored = current(agent.slug)
      assert Version.definition(restored) == Version.definition(free)
      assert Repo.get!(Change, restored.change_id).restores_ref == "agent_versions:#{agent.id}:4"
    end

    @tag spec: "ontic.agents.permission_picker"
    test "the permission picker offers run free and ask, and a pick saves a version", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/agents/triage-pm")
      render_async(view)

      assert ids(view, "#permission-picker [role=radio]") == [
               "permission-run_free",
               "permission-ask"
             ]

      assert has_element?(view, "#permission-run_free[aria-checked=true]")

      view |> element("#permission-ask") |> render_click()

      assert has_element?(view, "#toast-info", "Saved as v2.")
      assert has_element?(view, "#permission-ask[aria-checked=true]")
      assert %Version{n: 2, permission: :ask} = current("triage-pm")
    end

    test "every login can be picked, marked or not, and nothing asks for a mark", %{conn: conn} do
      project = agent_env()
      create!("env-pm-al", %{name: "Env PM", project_id: project.id})

      create!("contract-pm", %{
        project_id: Projects.get_by_slug("triage").id,
        profile: "contractor"
      })

      {:ok, view, _html} = live(conn, ~p"/agents/env-pm-al")
      render_async(view)

      for name <- ~w(contractor work k3 personal),
          do: assert(has_element?(view, "#pick-claude-#{name}:not([disabled])"))

      refute has_element?(view, "[id^=mark-personal]")
      refute has_element?(view, "[id^=reason-claude]")

      view |> element("#pick-claude-contractor") |> render_click()
      refute has_element?(view, "#agent-refusal")
    end

    @tag spec: ["ontic.domains.req.owner_any_login", "ontic.agents.runs_on_domain_rule"]
    test "the page of a personal project's agent saves a work login", %{conn: conn} do
      project = agent_env()
      create!("env-pm-al", %{name: "Env PM", project_id: project.id})
      {:ok, _} = Agents.update(:owner, "env-pm-al", %{skills: ["ticket"]}, 1)

      {:ok, view, _html} = live(conn, ~p"/agents/env-pm-al")
      render_async(view)
      render_click(view, "pick_profile", %{"harness" => "claude", "profile" => "k3"})

      refute has_element?(view, "#agent-refusal")
      assert %Version{n: 3, profile: "k3"} = current("env-pm-al")
    end

    @tag spec: "ontic.web.shell.req.field_states"
    test "an edit to the instructions marks the field dirty beside a Not saved lamp and guards leaving until it saves",
         %{conn: conn} do
      pm = fresh_pm!()
      saved = current(pm.slug).instructions
      {:ok, view, _html} = live(conn, ~p"/agents/#{pm.slug}")
      render_async(view)
      refute has_element?(view, "#instructions-input[data-dirty]")
      # The leave guard sits on the form and asks only while the field's text
      # differs from data-saved, the saved text, which a draft never moves.
      assert has_element?(view, "#instructions-form[phx-hook=LeaveGuard][data-leave]")
      assert saved_text(view) == saved

      view |> form("#instructions-form", instructions: "Ask first.") |> render_change()

      assert has_element?(view, "#instructions-input[data-dirty].border-l-turn-ink")
      assert has_element?(view, "#instructions-unsaved")
      assert saved_text(view) == saved

      view |> form("#instructions-form", instructions: "Ask first.") |> render_submit()

      refute has_element?(view, "#instructions-input[data-dirty]")
      refute has_element?(view, "#instructions-unsaved")
      assert saved_text(view) == "Ask first."
    end

    @tag spec: "ontic.agents.definition_fields"
    test "a chip's id is safe for any item, and an add that lands tells the box to clear", %{
      conn: conn
    } do
      assert AgentComponents.chip_id("mcpd_mounts", "jira") == "chip-mcpd_mounts-jira"
      odd = AgentComponents.chip_id("skills", "release notes/v2")
      assert odd =~ ~r/\Achip-skills-release-notes-v2-[a-z0-9]+\z/
      refute AgentComponents.chip_id("skills", "a b") == AgentComponents.chip_id("skills", "a/b")

      pm = fresh_pm!()
      {:ok, view, _html} = live(conn, ~p"/agents/#{pm.slug}")
      render_async(view)

      view |> form("#add-skills", item: "release notes/v2") |> render_submit()
      assert_push_event(view, "chip-added", %{field: "skills"})
      assert "release notes/v2" in current(pm.slug).skills
      assert has_element?(view, "##{odd}", "release notes/v2")

      view |> element("##{odd} button") |> render_click()
      refute "release notes/v2" in current(pm.slug).skills

      # A blank add changes nothing and leaves the box as typed.
      view |> form("#add-skills", item: "  ") |> render_submit()
      refute_push_event(view, "chip-added", %{field: "skills"})
    end

    @tag spec: "ontic.helpers.any_agent"
    test "a switch turned off takes the tools every agent has away from this one", %{conn: conn} do
      holds? = fn name ->
        agent = Ontic.Agents.get("helper")
        session = Ontic.ToolsHelpers.session!(agent, %{kind: :helper})
        ctx = Ontic.ToolsHelpers.ctx(session)
        name in Enum.map(Ontic.Tools.list(ctx), & &1["name"])
      end

      {:ok, view, _html} = live(conn, ~p"/agents/helper")
      render_async(view)

      # No version ever named these, so nobody chose against them.
      for {id, tool} <- [
            {"workers", "workers_start"},
            {"helpers", "helpers_ask"},
            {"flows", "flows_start"},
            {"messages", "messages_send"}
          ] do
        switch = "#tool-#{id}-all"
        assert has_element?(view, switch <> "[aria-checked=true]")
        assert holds?.(tool)

        view |> element(switch) |> render_click()
        assert has_element?(view, switch <> "[aria-checked=false]")
        refute holds?.(tool)
      end

      view |> element("#tool-helpers-all") |> render_click()
      assert has_element?(view, "#tool-helpers-all[aria-checked=true]")
      assert holds?.("helpers_ask")
      refute holds?.("workers_start")
      refute holds?.("flows_start")
    end

    @tag spec: [
           "ontic.web.shell.req.switch_states",
           "ontic.agents.helpers_granted",
           "ontic.agents.first_tap"
         ]
    test "tool switches show on and off, a click saves toggle_tool, and off Claude the built-in switch is locked on",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/agents/triage-pm")
      render_async(view)

      assert has_element?(view, "#tool-ontology-all[role=switch][aria-checked=true]")
      assert has_element?(view, "#tool-projects-all[role=switch][aria-checked=false]")
      assert has_element?(view, "#tool-builtin[aria-checked=true]:not([disabled])")
      assert has_element?(view, "#tool-shared-all[aria-label='Shared folder'][aria-checked=true]")
      assert has_element?(view, "#tool-messages-all[aria-label=Messages][aria-checked=true]")

      assert has_element?(
               view,
               "#tool-switches li",
               "Send messages to other agents and reply to them."
             )

      assert has_element?(
               view,
               "#tools",
               "Switches save right away, and Restore undoes any change."
             )

      assert has_element?(
               view,
               "#tools",
               "Permission changes apply right away. Other changes apply on the next session."
             )

      assert has_element?(
               view,
               "#tool-archive-search[aria-label='Search the archive'][aria-checked=true]"
             )

      assert has_element?(
               view,
               "#tools",
               "Read standing facts and propose candidates for the backfill."
             )

      view |> element("#tool-shared-all") |> render_click()
      assert has_element?(view, "#tool-shared-all[aria-checked=false]")
      assert %Version{n: 2, tools: tools} = current("triage-pm")
      refute "shared.*" in tools

      {:ok, helper, _html} = live(conn, ~p"/agents/helper")
      render_async(helper)
      assert has_element?(helper, "#tool-shared-all[aria-checked=false]")

      assert has_element?(
               helper,
               "#tool-shared-list[aria-label='List shared files'][aria-checked=true]"
             )

      # Codex cannot run with its own tools off, so the switch stays on.
      view |> element("#harness-codex") |> render_click()
      view |> element("#pick-codex-team") |> render_click()
      refute has_element?(view, "#harness-confirm")
      assert %Version{n: 3, harness: :codex} = current("triage-pm")

      assert has_element?(view, "#tool-builtin[aria-checked=true][disabled]")
      assert text(view, "#tool-builtin-locked") == "Codex cannot switch them off."

      assert_raise ArgumentError, ~r/disabled/, fn ->
        view |> element("#tool-builtin") |> render_click()
      end

      assert %Version{n: 3, builtin_tools: true} = current("triage-pm")
    end
  end

  describe "effort" do
    setup :seed

    @tag spec: ["ontic.agents.effort", "ontic.helpers.models_catalog"]
    test "Codex offers all seven effort levels in a wrapping control on both agent forms", %{
      conn: conn
    } do
      agent = create!("codex-effort", %{harness: :codex, model: "gpt-6.2-sol"})
      {:ok, edit, _html} = live(conn, "/agents/#{agent.slug}")
      render_async(edit)
      {:ok, new, _html} = live(conn, "/agents/new")
      render_click(new, "browse", %{"harness" => "codex"})

      for view <- [edit, new] do
        assert has_element?(view, "#effort-picker.flex-wrap[role=radiogroup]")

        assert ids(view, "#effort-picker [role=radio]") ==
                 Enum.map(
                   ["" | ~w(low medium high xhigh max ultra persistent)],
                   &("effort-picker-" <> &1)
                 )

        view |> element("#effort-picker-persistent") |> render_click()
        assert has_element?(view, "#effort-picker-persistent[aria-checked=true]", "Persistent")
      end
    end
  end

  describe "blueprints, promoted tools, autonomy, host affinity and standing loops" do
    setup :seed

    @tag spec: "ontic.agents.blueprint_autonomy_loops"
    test "promoted tool switches can be toggled on any custom agent", %{conn: conn} do
      agent =
        create!("promoted-tools-#{System.unique_integer([:positive])}", %{tools: ["ontology.*"]})

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.slug}")
      render_async(view)

      promoted = [
        {"#tool-watches-all", "watches.*"},
        {"#tool-pr-all", "pr.*"},
        {"#tool-decisions-all", "decisions.*"},
        {"#tool-commitments-all", "commitments.*"},
        {"#tool-routines-all", "routines.*"},
        {"#tool-conversations-read", "conversations.read"},
        {"#tool-logs-all", "logs.*"}
      ]

      for {selector, grant} <- promoted do
        assert has_element?(view, "#{selector}[aria-checked=false]")
        view |> element(selector) |> render_click()
        assert has_element?(view, "#{selector}[aria-checked=true]")
        assert grant in current(agent.slug).tools
      end
    end

    @tag spec: "ontic.agents.blueprint_autonomy_loops"
    test "blueprint picker on /agents/new prefills role, instructions, tools, autonomy and host affinity while remaining editable",
         %{conn: conn} do
      u = System.unique_integer([:positive])
      {:ok, project} = Projects.create(:owner, %{name: "Blueprint #{u}", domain: :work})
      {:ok, view, _html} = live(conn, ~p"/agents/new")

      assert has_element?(view, "#blueprint-picker")
      assert has_element?(view, "#blueprint-project_pm")
      assert has_element?(view, "#blueprint-slack_jira_monitor")
      assert has_element?(view, "#blueprint-pr_watchdog")
      assert has_element?(view, "#blueprint-research_analyst")
      assert has_element?(view, "#blueprint-worker_template")

      # Sticky bar inside #main must not double-offset the phone tab bar;
      # allowlist Save button and live-session copy stay hidden before creation.
      assert has_element?(view, "#new-agent-bar.sticky.bottom-0")
      refute has_element?(view, "#new-agent-bar.max-desk\\:bottom-safe-tabbar")
      refute has_element?(view, "#agent-autonomy-save-allowlists")
      refute render(view) =~ "Changes take effect on running and new sessions."

      # Coordination grants count toward the Autonomy active badge too.
      view |> element("#agent-autonomy-routines_auto-allow") |> render_click()
      assert has_element?(view, "#agent-autonomy-active", "Autonomy active")
      assert has_element?(view, "#agent-autonomy-count", "1")

      # Pick Slack & Jira Monitor blueprint
      view |> element("#blueprint-slack_jira_monitor") |> render_click()
      assert has_element?(view, "#blueprint-slack_jira_monitor[aria-checked=true]")
      assert has_element?(view, "#tool-watches-all[aria-checked=true]")
      assert has_element?(view, "#tool-routines-all[aria-checked=true]")
      assert has_element?(view, "#agent-autonomy-slack_react_mark-allow[aria-checked=true]")
      assert has_element?(view, "#agent-autonomy-active", "Autonomy active")
      assert has_element?(view, "#permission", "external writes without an Allow grant below")

      # Remain editable: set name, project, customize instructions, override autonomy and host affinity
      view
      |> form("#new-agent-form", %{
        "agent" => %{
          "name" => "Queue Monitor #{u}",
          "project_id" => project.id,
          "instructions" => "Monitor triage Slack channels and escalate blockers."
        }
      })
      |> render_change()

      view
      |> element("#agent-autonomy-slack_reply-allow")
      |> render_click()

      view
      |> form("#host-affinity-form", %{"default_instance" => "annex"})
      |> render_change()

      {:ok, show, _html} =
        view
        |> form("#new-agent-form", %{})
        |> render_submit()
        |> follow_redirect(conn)

      render_async(show)

      slug = "queue-monitor-#{u}"
      v1 = current(slug)

      assert v1.blueprint_role == "slack_jira_monitor"
      assert v1.default_instance == "annex"
      assert v1.autonomy["slack_react_mark"] == true
      assert v1.autonomy["slack_reply"] == true
      assert "watches.*" in v1.tools
      assert "routines.*" in v1.tools
      assert v1.instructions == "Monitor triage Slack channels and escalate blockers."

      assert has_element?(show, "#agent-blueprint", "Slack & Jira Monitor")
      assert has_element?(show, "#agent-default-instance", "annex")
    end

    @tag spec: "ontic.agents.blueprint_autonomy_loops"
    test "autonomy overrides, allowlists, host affinity, version diff and Restore work end to end",
         %{conn: conn} do
      u = System.unique_integer([:positive])
      {:ok, project} = Projects.create(:owner, %{name: "AutoAgent #{u}", domain: :work})
      {:ok, project} = Projects.update_autonomy(project, %{"slack_reply" => true})

      slug = "ops-agent-#{u}"

      agent =
        create!(slug, %{
          project_id: project.id,
          blueprint_role: "project_pm",
          default_instance: "homebox",
          autonomy: %{"jira_comment" => true}
        })

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.slug}")
      render_async(view)

      # Shows inherited project grant and agent override
      assert has_element?(view, "#agent-autonomy-slack_reply-inherit[aria-checked=true]")
      assert has_element?(view, "#autonomy-row-slack_reply", "Inherits Allow")
      assert has_element?(view, "#agent-autonomy-jira_comment-allow[aria-checked=true]")
      assert has_element?(view, "#agent-autonomy-active", "Autonomy active")

      # Override slack_reply to Ask -> writes v2
      view |> element("#agent-autonomy-slack_reply-ask") |> render_click()
      v2 = current(slug)
      assert v2.n == 2
      assert v2.autonomy["slack_reply"] == false
      assert v2.autonomy["jira_comment"] == true

      # Save allowlists -> writes v3
      view
      |> form("#agent-autonomy-allowlists", %{
        "autonomy" => %{
          "slack_channels" => "C09OPS",
          "jira_projects" => "INFRA"
        }
      })
      |> render_submit()

      v3 = current(slug)
      assert v3.n == 3
      assert v3.autonomy["slack_channels"] == ["C09OPS"]
      assert v3.autonomy["jira_projects"] == ["INFRA"]
      assert has_element?(view, "#agent-autonomy-reset-slack")
      assert has_element?(view, "#agent-autonomy-reset-jira")

      # Change host affinity to sparebox -> writes v4
      view
      |> form("#host-affinity-form", %{"default_instance" => "sparebox"})
      |> render_change()

      v4 = current(slug)
      assert v4.n == 4
      assert v4.default_instance == "sparebox"
      assert has_element?(view, "#agent-default-instance", "sparebox")

      # Diff compares blueprint_role, default_instance, and autonomy across versions
      v1 = Repo.get_by!(Version, agent_id: agent.id, n: 1)
      diff_lines = Diff.diff(v1, v4)
      assert {:removed, "Preferred host: homebox"} in diff_lines
      assert {:added, "Preferred host: sparebox"} in diff_lines
      assert {:added, "Autonomy: Reply in Slack threads = Ask"} in diff_lines
      assert {:added, "Autonomy: Slack channel IDs = C09OPS"} in diff_lines

      # UI Show changes on v4 shows host diff
      view |> element("#version-4-toggle") |> render_click()
      assert has_element?(view, "#version-4-diff", "Preferred host: sparebox")

      # Restore v1 restores default_instance, blueprint_role, and autonomy as v5
      view |> element("#restore-1") |> render_click()
      v5 = current(slug)
      assert v5.n == 5
      assert v5.blueprint_role == "project_pm"
      assert v5.default_instance == "homebox"
      assert v5.autonomy == %{"jira_comment" => true}
    end

    @tag spec: "ontic.agents.blueprint_autonomy_loops"
    test "standing loops card attaches routines via sheet, toggles routines and stops active watches",
         %{conn: conn} do
      u = System.unique_integer([:positive])
      {:ok, project} = Projects.create(:owner, %{name: "Loops #{u}", domain: :work})
      slug = "loop-agent-#{u}"

      agent =
        create!(slug, %{
          project_id: project.id,
          blueprint_role: "project_pm",
          permission: :run_free
        })

      version = current(slug)

      session =
        Repo.insert!(%Ontic.Sessions.Session{
          agent_id: agent.id,
          agent_version_id: version.id,
          kind: :chat,
          harness: version.harness,
          model: version.model,
          profile: version.profile,
          domain: :work,
          project_id: project.id,
          status: :running
        })

      {:ok, watch} =
        Ontic.Watches.create(session, %{
          "kind" => "interval",
          "label" => "Check deploy status #{u}",
          "interval_seconds" => 600
        })

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.slug}")
      render_async(view)

      assert has_element?(view, "#standing-loops")
      assert has_element?(view, "#agent-watch-#{watch.id}", "Check deploy status #{u}")

      # Open Add standing loop sheet, apply blueprint preset, and save
      view |> element("#add-standing-loop") |> render_click()
      assert has_element?(view, "#standing-loop-sheet")
      assert has_element?(view, "#loop-preset-0", "Weekday morning project brief")

      view |> element("#loop-preset-0") |> render_click()

      view
      |> form("#standing-loop-form", %{
        "loop" => %{
          "name" => "Morning sweep #{u}",
          "cadence" => "weekdays",
          "time" => "08:30",
          "delivery" => "own_thread",
          "prompt" => "Check active tickets and open pull requests."
        }
      })
      |> render_submit()

      refute has_element?(view, "#standing-loop-sheet")

      routine =
        Repo.get_by!(Ontic.Schedules.Schedule, agent_id: agent.id, name: "Morning sweep #{u}")

      assert has_element?(view, "#agent-routine-#{routine.id}", "Morning sweep #{u}")
      assert has_element?(view, "#toggle-routine-#{routine.id}[aria-checked=true]")

      # Pause routine
      view |> element("#toggle-routine-#{routine.id}") |> render_click()
      assert has_element?(view, "#toggle-routine-#{routine.id}[aria-checked=false]")
      assert Repo.get!(Ontic.Schedules.Schedule, routine.id).enabled == false

      # Stop active watch
      view |> element("#stop-watch-#{watch.id}") |> render_click()
      refute has_element?(view, "#agent-watch-#{watch.id}")
      assert Repo.get!(Ontic.Watches.Watch, watch.id).status == :cancelled
    end

    @tag spec: "ontic.web.shell.req.phone_rows"
    test "only instructions past half a phone's screen offer their whole height", %{conn: conn} do
      u = System.unique_integer([:positive])

      for {name, text, long?} <- [
            {"short", "Be brief.", false},
            {"long", String.duplicate("a line\n", 20), true}
          ] do
        agent = create!("#{name}-#{u}", %{instructions: text})
        {:ok, view, _html} = live(conn, ~p"/agents/#{agent.slug}")
        render_async(view)
        assert has_element?(view, "#instructions-full", "Show all") == long?
      end
    end

    @tag spec: "ontic.agents.archive_lifecycle"
    test "non-protected agents can be archived with Undo on /agents/:slug and /agents row menu, and restored via Show archived",
         %{conn: conn} do
      u = System.unique_integer([:positive])
      agent = create!("arch-ui-#{u}", %{name: "Arch UI #{u}"})

      # Code starts the helper by name, so its page never shows Archive agent.
      {:ok, helper_view, _html} = live(conn, ~p"/agents/helper")
      render_async(helper_view)
      refute has_element?(helper_view, "#archive-agent")
      refute has_element?(helper_view, "#agent-more")

      # Archive on /agents/:slug shows Undo toast and Undo restores.
      {:ok, show, _html} = live(conn, ~p"/agents/#{agent.slug}")
      render_async(show)
      assert has_element?(show, "#archive-agent", "Archive agent")
      assert has_element?(show, "#agent-more-archive[phx-click*=archive_agent]", "Archive agent")
      show |> element("#archive-agent") |> render_click()

      assert %DateTime{} = Repo.reload!(agent).archived_at
      assert has_element?(show, "#archive-agent-toast", "Archived Arch UI #{u}.")
      assert has_element?(show, "#agent-archived-lamp", "Archived")

      show |> element("#archive-agent-toast-undo") |> render_click()
      assert is_nil(Repo.reload!(agent).archived_at)
      refute has_element?(show, "#archive-agent-toast")

      # Archive from /agents <.row_menus> context menu shows Undo toast and hides from active list.
      {:ok, index, _html} = live(conn, ~p"/agents")
      assert has_element?(index, "#agents-chat #agent-row-#{agent.slug}")

      # Protected agent row menu omits Archive agent.
      render_hook(index, "ctx_open", %{
        "row" => "agent-row-helper",
        "x" => 100,
        "y" => 100
      })

      refute has_element?(index, "#agents-ctx-archive")

      render_hook(index, "ctx_open", %{
        "row" => "agent-row-#{agent.slug}",
        "x" => 100,
        "y" => 100
      })

      assert has_element?(index, "#agents-ctx-archive", "Archive agent")
      index |> element("#agents-ctx-archive") |> render_click()

      assert %DateTime{} = Repo.reload!(agent).archived_at
      assert has_element?(index, "#archive-agent-toast", "Archived Arch UI #{u}.")
      refute has_element?(index, "#agents-chat #agent-row-#{agent.slug}")

      # Toggling Show archived reveals the archived section and Restore brings the agent back.
      index |> element("#agents-show-archived") |> render_click()
      assert has_element?(index, "#agents-archived #agent-row-#{agent.slug}")
      assert has_element?(index, "#agent-restore-#{agent.slug}", "Restore")

      index |> element("#agent-restore-#{agent.slug}") |> render_click()
      assert is_nil(Repo.reload!(agent).archived_at)
      assert has_element?(index, "#agents-chat #agent-row-#{agent.slug}")
    end

    @tag spec: "ontic.agents.archive_lifecycle"
    test "the line after an archive says how many threads left the sidebar with it", %{conn: conn} do
      u = System.unique_integer([:positive])
      agent = create!("arch-count-#{u}", %{name: "Arch count #{u}"})
      {:ok, project} = Projects.create(:owner, %{name: "Arch count #{u}", domain: :work})
      {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: agent.id})

      thread! = fn attrs ->
        {:ok, thread} = Threads.create(project, attrs, by: :owner)
        thread
      end

      [_shown, settled, snoozed, archived] = for n <- 1..4, do: thread!.(%{title: "Thread #{n}"})
      _not_written_yet = thread!.(%{})
      {:ok, _settled} = Threads.settle(settled)
      {:ok, _snoozed} = Threads.snooze(snoozed, DateTime.add(DateTime.utc_now(), 1, :hour))
      {:ok, _archived} = Threads.archive(archived)

      {:ok, show, _html} = live(conn, ~p"/agents/#{agent.slug}")
      render_async(show)
      show |> element("#archive-agent") |> render_click()
      toast = "Archived Arch count #{u}. "

      assert has_element?(
               show,
               "#archive-agent-toast",
               toast <> "1 thread left the sidebar with it."
             )

      show |> element("#archive-agent-toast-undo") |> render_click()

      thread!.(%{title: "Thread 5"})
      {:ok, index, _html} = live(conn, ~p"/agents")
      render_hook(index, "ctx_open", %{"row" => "agent-row-#{agent.slug}", "x" => 1, "y" => 1})
      index |> element("#agents-ctx-archive") |> render_click()

      assert has_element?(
               index,
               "#archive-agent-toast",
               toast <> "2 threads left the sidebar with it."
             )
    end

    test "reserves blueprint clear slot height, keeps instructions height predictable, and paginates version history by 10",
         %{conn: conn} do
      # Video P2 #15: /agents/new reserves #blueprint-clear-slot height and fixed instructions height
      {:ok, new_view, _html} = live(conn, ~p"/agents/new")
      assert has_element?(new_view, "#blueprint-clear-slot[class*='min-h-(--o-control-xs)']")
      refute has_element?(new_view, "#blueprint-clear")

      assert has_element?(
               new_view,
               "#agent-instructions[class*='h-56'][class*='field-sizing-fixed']"
             )

      new_view |> element("#blueprint-project_pm") |> render_click()
      assert has_element?(new_view, "#blueprint-clear-slot #blueprint-clear", "Clear blueprint")

      new_view |> element("#blueprint-clear") |> render_click()
      assert has_element?(new_view, "#blueprint-clear-slot[class*='min-h-(--o-control-xs)']")
      refute has_element?(new_view, "#blueprint-clear")

      # Version pagination on /agents/:slug (LIMIT 10 + Show older versions)
      u = System.unique_integer([:positive])
      agent = create!("ver-page-#{u}", %{name: "Versioned #{u}"})

      agent =
        Enum.reduce(2..12, agent, fn i, acc ->
          {:ok, %{agent: updated}} =
            Agents.update(:owner, acc, %{instructions: "Revision #{i}"}, acc.version)

          updated
        end)

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.slug}")
      render_async(view)

      assert has_element?(view, "#history", "12")
      assert has_element?(view, "#versions-more", "Show older versions")
      assert has_element?(view, "#version-12")
      assert has_element?(view, "#version-3")
      refute has_element?(view, "#version-2")

      view |> element("#versions-more") |> render_click()
      assert has_element?(view, "#version-2")
      assert has_element?(view, "#version-1")
      refute has_element?(view, "#versions-more")
    end
  end
end
