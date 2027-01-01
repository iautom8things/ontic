defmodule OnticWeb.DomainFocusTest do
  # The owner's domain focus (ontic.web.shell.req.domain_focus): it hides the
  # other domain's rows on every list and feed, follows them across open
  # tabs, and never refuses a direct link (ontic.domains.req.focus_never_fences).
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FleetStub, Holds, Ledger, Projects, Repo, Threads, ToolsHelpers}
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
    assert has_element?(agents, "#agent-row-operator")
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
  test "a focus hides nothing that waits on Home and says how many agents it hides", ctx do
    work = item!("Cedar report #{ctx.u}", ctx.work)
    personal = item!("Garden report #{ctx.u}", ctx.personal)

    {:ok, view, _html} = live(ctx.conn, ~p"/")
    assert has_element?(view, "#waiting-row-item-#{work.id}")
    assert has_element?(view, "#waiting-row-item-#{personal.id}")

    all = waiting(view)
    pick(view, :work)

    assert has_element?(view, "#waiting-row-item-#{work.id}")
    assert has_element?(view, "#waiting-row-item-#{personal.id}")
    assert waiting(view) == all
    assert has_element?(view, "#nav-home-count", Integer.to_string(all))
    refute has_element?(view, "#thread-row-#{ctx.personal.pm.slug}")
    assert has_element?(view, "#home-focus [data-hidden]", "personal agent")

    view |> element("#home-focus-all") |> render_click()
    refute has_element?(view, "#home-focus")
  end

  @tag spec: "ontic.web.shell.req.domain_focus"
  test "a stuck thread of the other domain stays in the lists", ctx do
    ToolsHelpers.session!(ctx.personal.pm, %{
      status: :ended,
      end_reason: :crashed,
      ended_at: DateTime.utc_now()
    })

    DomainFocus.set(:work)
    {:ok, list, _html} = live(ctx.conn, ~p"/threads")
    render_async(list)
    assert has_element?(list, "#threads-list #thread-row-#{ctx.personal.pm.slug}")
    {:ok, home, _html} = live(ctx.conn, ~p"/")
    assert has_element?(home, "#rail #thread-row-#{ctx.personal.pm.slug}")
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
    assert has_element?(view, "#waiting-row-item-#{personal.id}")
    assert waiting(view) == all

    {:ok, sessions, _html} = live(ctx.conn, ~p"/sessions")
    render_async(sessions)
    assert has_element?(sessions, "#session-row-" <> chief.id)
    refute has_element?(sessions, "#session-row-" <> garden.id)
  end

  @tag spec: ["ontic.web.shell.req.domain_focus", "ontic.web.shell.req.live_fields"]
  test "Personal hides a standalone Work thread that runs", ctx do
    {:ok, thread} =
      Threads.create_standalone(%{harness: :claude, profile: "work"}, by: :owner)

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

    pick(list, :work, [rail])
    assert has_element?(rail, home_link)

    for view <- [list, rail], do: assert(has_element?(view, row <> "[data-presence=working]"))

    pick(list, :personal, [rail])
    refute has_element?(rail, home_link)

    for view <- [list, rail], do: refute(has_element?(view, row))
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
           refs:
             Map.reject(
               %{"session_id" => session_id, "fact_ids" => [Ecto.UUID.generate()]},
               &(elem(&1, 1) == nil)
             )
         })}
      end)

    item
  end

  @tag spec: ["ontic.web.shell.req.palette_scope", "ontic.web.shell.req.domain_focus"]
  test "Search says that it keeps to Work, counts what that hides and shows it on a tap", ctx do
    [work, personal] = twins!(ctx)
    DomainFocus.set(:work)
    {:ok, view, _html} = live(ctx.conn, ~p"/instances")

    # Before a word is typed.
    assert has_element?(view, "#palette-scope [data-domain=work]", "Work")
    assert has_element?(view, "#palette-scope-switch", "Search all")

    search(view, "zeppelin")
    assert has_element?(view, "#palette-options a[href='/chat/#{work.id}']")
    refute has_element?(view, "#palette-options a[href='/chat/#{personal.id}']")
    assert has_element?(view, "#palette-scope-switch", "1 more in Personal")
    assert has_element?(view, "#palette-searched", "Messages in Personal were not searched.")

    view |> element("#palette-scope-switch") |> render_click()
    settle(view)

    for %{id: id} <- [work, personal],
        do: assert(has_element?(view, "#palette-options a[href='/chat/#{id}']"))

    assert has_element?(view, "#palette-scope[data-wide]", "All domains")
    assert has_element?(view, "#palette-scope-switch", "Show Work only")
    refute has_element?(view, "#palette-searched", "Personal")
    # The sidebar stays where it was.
    assert DomainFocus.get() == :work
    assert has_element?(view, "#domain-switch-work[aria-checked=true]")

    # What the page sends when Search closes.
    render_hook(view, "palette-scope", %{"all" => false})
    settle(view)
    refute has_element?(view, "#palette-options a[href='/chat/#{personal.id}']")
    assert has_element?(view, "#palette-scope-switch", "1 more in Personal")

    # Nothing here holds the words, and something there does.
    search(view, "garden #{ctx.u}")
    assert has_element?(view, "#palette-no-results", "No matches in Work.")
    assert view |> element("#palette-scope-switch") |> render() =~ ~r/\d more in Personal/

    DomainFocus.set(:all)
    settle(view)
    refute has_element?(view, "#palette-scope")
  end

  @tag spec: "ontic.web.shell.req.palette_scope"
  test "a machine for work only, and a link for work only, hint at nothing personal in Search",
       ctx do
    twins!(ctx)
    FleetStub.use_stub!()

    agents =
      for domain <- ~w(work personal) do
        %{
          "slug" => domain <> "-pm",
          "name" => "Zeppelin " <> domain,
          "domain" => domain,
          "presence" => "off"
        }
      end

    link! = fn domains ->
      peer = %{status: :online, allowed_domains: domains, snapshot: %{"agents" => agents}}
      FleetStub.peer!("annex", peer)
      {:ok, view, _html} = live(ctx.conn, ~p"/instances")
      search(view, "zeppelin")
      view
    end

    DomainFocus.set(:work)
    assert has_element?(link!.([:work, :personal]), "#palette-scope-switch", "2 more in Personal")
    assert has_element?(link!.([:work]), "#palette-scope-switch", "1 more in Personal")

    Ontic.TestEnv.put(Ontic.Instances.Config, domains: [:work])
    view = link!.([:work, :personal])
    assert has_element?(view, "#palette-scope [data-domain=work]")
    assert has_element?(view, "#palette-scope-switch", "Search all")
    refute has_element?(view, "#palette-scope", "ersonal")
    refute has_element?(view, "#palette-searched", "ersonal")
  end

  @tag spec: ["ontic.web.shell.req.palette_scope", "ontic.domains.req.spaces"]
  test "Search in a space counts what stands outside it, of both domains", ctx do
    on_exit(fn -> Ontic.Spaces.forget_for_test() end)
    [_work, personal] = twins!(ctx)
    {:ok, space} = Ontic.Spaces.create(:personal, "Homelab")
    {:ok, _} = Ontic.Spaces.move_project(ctx.personal.project.id, space.id)
    {:ok, other} = Projects.create(:owner, %{name: "Zeppelin shed", domain: :personal})
    DomainFocus.set({:space, space.slug})

    {:ok, view, _html} = live(ctx.conn, ~p"/instances")
    search(view, "zeppelin")
    assert has_element?(view, "#palette-scope [data-space=#{space.slug}]", "Homelab")
    assert has_element?(view, "#palette-options a[href='/chat/#{personal.id}']")
    refute has_element?(view, "#palette-options a[href='/projects/#{other.slug}']")
    assert has_element?(view, "#palette-scope-switch", "2 more outside Homelab")

    view |> element("#palette-scope-switch") |> render_click()
    settle(view)
    assert has_element?(view, "#palette-options a[href='/projects/#{other.slug}']")
  end

  # The same words on both sides of the wall.
  defp twins!(ctx) do
    for side <- [ctx.work, ctx.personal] do
      {:ok, thread} = Threads.create(side.project, %{title: "Zeppelin mooring"}, by: :owner)
      thread
    end
  end

  defp search(view, words) do
    view |> form("#palette-form", %{"q" => words}) |> render_change()
    settle(view)
  end

  defp settle(view) do
    render(view)
    render_async(view, 5_000)
    render(view)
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
