defmodule OnticWeb.DomainFocusTest do
  # The owner's domain focus (ontic.web.shell.req.domain_focus): it hides the
  # other domain's rows on every list and feed, follows them across open
  # tabs, and never refuses a direct link (ontic.domains.req.focus_never_fences).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Holds, Ledger, Projects, Repo, Threads, ToolsHelpers}
  alias Ontic.Pending.Item
  alias OnticWeb.DomainFocus

  setup :register_and_log_in_owner

  setup do
    s = ToolsHelpers.seed!()
    u = System.unique_integer([:positive])
    work = project!("Cedar #{u}", :work, s, "cedar-pm-#{u}")
    personal = project!("Garden #{u}", :personal, s, "garden-pm-#{u}")
    %{s: s, u: u, work: work, personal: personal}
  end

  # A project with its own chat agent as lead, on the chief's personal
  # profile, which serves either domain.
  defp project!(name, domain, s, pm_slug) do
    {:ok, project} = Projects.create(:owner, %{name: name, domain: domain})
    version = Agents.current_version(s.chief)

    {:ok, %{agent: pm}} =
      Agents.create(:owner, %{
        slug: pm_slug,
        name: name <> " PM",
        kind: :chat,
        project_id: project.id,
        harness: version.harness,
        model: version.model,
        profile: version.profile,
        permission: version.permission,
        tools: version.tools
      })

    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: pm.id})
    %{project: project, pm: pm}
  end

  # A pick broadcasts; each page then hands its rail and More sheet the
  # focus with send_update, one message later. One render per page lets
  # those land before the test looks. The rail's head holds the strip.
  defp pick(view, focus, others \\ []) do
    view |> element("#domain-switch-#{focus}") |> render_click()
    Enum.each([view | others], &render/1)
  end

  describe "the preference" do
    @tag spec: "ontic.web.shell.req.domain_focus"
    test "get, set and matches? keep one focus per test owner and announce each change" do
      assert DomainFocus.get() == :all
      Phoenix.PubSub.subscribe(Ontic.PubSub, DomainFocus.topic())

      DomainFocus.set(:work)
      assert_receive {:domain_focus_changed, :work}
      assert DomainFocus.get() == :work
      assert Task.await(Task.async(&DomainFocus.get/0)) == :work

      parent = self()
      spawn(fn -> send(parent, {:outsider, DomainFocus.get()}) end)
      assert_receive {:outsider, :all}

      assert DomainFocus.matches?(:personal, :all)
      assert DomainFocus.matches?(nil, :work)
      assert DomainFocus.matches?(:work, :work)
      refute DomainFocus.matches?(:personal, :work)
      refute DomainFocus.matches?(:work, :personal)
      assert DomainFocus.parse("personal") == {:ok, :personal}
      assert DomainFocus.parse("everything") == :error
    end
  end

  @tag spec: ["ontic.web.shell.req.domain_focus", "ontic.web.shell.req.rail"]
  test "Work hides personal threads in every open tab, and All brings them back", ctx do
    {:ok, threads, _html} = live(ctx.conn, ~p"/threads")
    render_async(threads)
    {:ok, agents, _html} = live(ctx.conn, ~p"/agents")
    work_row = "#thread-row-" <> ctx.work.pm.slug
    personal_row = "#thread-row-" <> ctx.personal.pm.slug

    assert has_element?(threads, personal_row)
    assert has_element?(threads, "#domain-switch-all[aria-checked=true]")
    refute has_element?(threads, "#threads-focus")

    pick(threads, :work, [agents])

    assert has_element?(threads, "#domain-switch-work[aria-checked=true]")
    assert has_element?(threads, work_row)
    refute has_element?(threads, personal_row)
    assert has_element?(threads, "#threads-focus", "Showing work only.")
    assert has_element?(threads, "#threads-focus [data-hidden]", "personal thread")

    assert has_element?(agents, "#domain-switch-work[aria-checked=true]")
    assert has_element?(agents, "#more-domain-focus-work[aria-checked=true]")
    assert has_element?(agents, "#agent-row-" <> ctx.work.pm.slug)
    assert has_element?(agents, "#agent-row-chief-of-staff")
    assert has_element?(agents, "#agent-row-diagnose")
    refute has_element?(agents, "#agent-row-" <> ctx.personal.pm.slug)
    assert has_element?(agents, "#rail " <> work_row)
    refute has_element?(agents, "#rail " <> personal_row)
    assert has_element?(agents, "#agents-focus")

    threads |> element("#threads-focus-all") |> render_click()
    Enum.each([threads, agents], &render/1)

    assert has_element?(threads, personal_row)
    refute has_element?(threads, "#threads-focus")
    assert has_element?(agents, "#agent-row-" <> ctx.personal.pm.slug)
    assert has_element?(agents, "#rail " <> personal_row)
  end

  @tag spec: ["ontic.web.shell.req.domain_focus", "ontic.domains.req.focus_never_fences"]
  test "under Work a personal page still opens from its link and lights its rail row", ctx do
    DomainFocus.set(:work)
    session = ToolsHelpers.session!(ctx.personal.pm, %{domain: :personal})

    for path <- [
          ~p"/projects/#{ctx.personal.project.slug}",
          ~p"/chat/#{ctx.personal.pm.slug}",
          ~p"/agents/#{ctx.personal.pm.slug}",
          ~p"/sessions/#{session.id}"
        ] do
      assert ctx.conn |> get(path) |> html_response(200)
    end

    {:ok, view, _html} = live(ctx.conn, ~p"/chat/#{ctx.personal.pm.slug}")

    current =
      view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#rail [aria-current=page]")

    assert LazyHTML.attribute(current, "id") == ["thread-row-" <> ctx.personal.pm.slug]
    assert Projects.get_by_slug(ctx.personal.project.slug, as: :owner).domain == :personal
  end

  @tag spec: "ontic.attention.domain_focus"
  test "Home hides the other domain's waiting rows and says how many", ctx do
    work = item!("Cedar report #{ctx.u}", ctx.work)
    personal = item!("Garden report #{ctx.u}", ctx.personal)

    {:ok, view, _html} = live(ctx.conn, ~p"/")
    assert has_element?(view, "#waiting-row-item-#{work.id}")
    assert has_element?(view, "#waiting-row-item-#{personal.id}")

    all = waiting(view)
    pick(view, :work)

    assert has_element?(view, "#waiting-row-item-#{work.id}")
    refute has_element?(view, "#waiting-row-item-#{personal.id}")
    assert has_element?(view, "#home-focus [data-hidden]", "personal item")

    # The rail and the dock count only the rows the focus shows.
    [hidden] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#home-focus [data-hidden]")
      |> LazyHTML.attribute("data-hidden")

    assert waiting(view) == all - String.to_integer(hidden)
    assert has_element?(view, "#nav-home-count", Integer.to_string(waiting(view)))
    refute has_element?(view, "#your-agents a[href='/chat/#{ctx.personal.pm.slug}']")

    view |> element("#home-focus-all") |> render_click()

    assert has_element?(view, "#waiting-row-item-#{personal.id}")
    refute has_element?(view, "#home-focus")
  end

  # The orange count on the phone header's Threads link.
  defp waiting(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#thread-back-count")
    |> LazyHTML.text()
    |> String.trim()
    |> String.to_integer()
  end

  @tag spec: ["ontic.attention.domain_focus", "ontic.web.shell.req.domain_focus"]
  test "the chief's waiting rows and a cross-domain hold show and count under Work", ctx do
    assert DomainFocus.domain_of(%{slug: "triage-pm", session_id: nil}, DomainFocus.lookup()) ==
             :work

    # The chief's session carries its personal profile's domain.
    chief = ToolsHelpers.session!(ctx.s.chief, %{domain: :personal})
    garden = ToolsHelpers.session!(ctx.personal.pm, %{domain: :personal})
    chief_item = item!("Chief report #{ctx.u}", %{project: nil, pm: ctx.s.chief}, chief.id)
    personal = item!("Garden report #{ctx.u}", ctx.personal)

    {:ok, cross} =
      Holds.open_cross_domain(
        garden,
        %{
          to: ctx.work.pm.slug,
          sender: ctx.personal.pm.name,
          target: ctx.work.pm.name,
          sender_domain: :personal,
          target_domain: :work,
          target_session_id: nil,
          target_agent_id: ctx.work.pm.id
        },
        "Pull the numbers.",
        "messages.send"
      )

    {:ok, view, _html} = live(ctx.conn, ~p"/")
    all = waiting(view)
    pick(view, :work)

    assert has_element?(view, "#waiting-row-item-#{chief_item.id}")
    assert has_element?(view, "#waiting-row-cross-#{cross.ref}")
    refute has_element?(view, "#waiting-row-item-#{personal.id}")
    assert waiting(view) == all - 1

    {:ok, sessions, _html} = live(ctx.conn, ~p"/sessions")
    render_async(sessions)
    assert has_element?(sessions, "#session-row-" <> chief.id)
    refute has_element?(sessions, "#session-row-" <> garden.id)
  end

  @tag spec: ["ontic.web.shell.req.domain_focus", "ontic.web.shell.req.live_fields"]
  test "Personal hides a standalone Work thread and its live filename", ctx do
    {:ok, thread} =
      Threads.create_standalone(%{harness: :claude, profile: "work"}, by: :owner)

    session =
      ToolsHelpers.session!(Agents.get(thread.agent_id), %{
        thread_id: thread.id,
        harness: thread.harness,
        profile: thread.profile,
        domain: :work
      })

    {:ok, list, _} = live(ctx.conn, ~p"/threads")
    render_async(list)
    {:ok, rail, _} = live(ctx.conn, ~p"/")
    home_link = "#your-agents a[href='/chat/#{thread.id}']"
    row = "#thread-row-" <> thread.id
    activity = {:rail_activity, session.id, "Reading payroll.csv"}

    pick(list, :work, [rail])
    assert has_element?(rail, home_link)

    for view <- [list, rail] do
      send(view.pid, activity)
      render(view)
      assert has_element?(view, row <> " [data-current-activity]", "payroll.csv")
    end

    pick(list, :personal, [rail])
    refute has_element?(rail, home_link)

    for view <- [list, rail] do
      send(view.pid, activity)
      render(view)
      refute has_element?(view, row)
      refute has_element?(view, "[data-current-activity]", "payroll.csv")
    end
  end

  defp item!(summary, %{project: project, pm: pm}, session_id \\ nil) do
    {:ok, {_change, item}} =
      Ledger.transact({:system, :test}, "Raised a report", fn _change ->
        {:ok,
         Repo.insert!(%Item{
           kind: :report,
           summary: summary,
           project_id: project && project.id,
           agent_id: pm.id,
           refs: if(session_id, do: %{"session_id" => session_id}, else: %{})
         })}
      end)

    item
  end

  @tag spec: "ontic.web.shell.req.domain_switch"
  test "/projects reads a space focus as its domain", ctx do
    on_exit(fn -> Ontic.Spaces.forget_for_test() end)
    {:ok, space} = Ontic.Spaces.create(:personal, "Homelab")
    {:ok, _} = Ontic.Spaces.move_project(ctx.personal.project.id, space.id)
    DomainFocus.set({:space, space.slug})

    {:ok, view, _html} = live(ctx.conn, ~p"/projects")
    assert has_element?(view, "#projects-domain-personal[aria-checked=true]")
    assert has_element?(view, "#project-row-" <> ctx.personal.project.slug)
    refute has_element?(view, "#project-row-" <> ctx.work.project.slug)
  end
end
