defmodule OnticWeb.InstancesProfilesTest do
  # /instances?tab=profiles against this test's own host catalog rows and a
  # fake agent-usage: the harness cards, sign-in and weekly headroom, Not on
  # this Mac, mapping a profile each way, the work-only host and Add a
  # profile. Every profile it maps is new to this test, so no seeded row
  # changes.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Domains, HostCatalog, Instances}

  @fixture Path.expand("../../fixtures/claude/agent_usage.json", __DIR__)

  setup :register_and_log_in_owner

  setup do
    bin = Path.expand("../../support/bin", __DIR__)

    Ontic.TestEnv.put(Ontic.Usage,
      env: [
        {"PATH", bin <> ":" <> System.get_env("PATH", "")},
        {"FAKE_AGENT_USAGE_OUT", @fixture}
      ]
    )

    %{fresh: "fresh#{System.unique_integer([:positive])}"}
  end

  defp catalog!(claude) do
    HostCatalog.put_for_test(%{profiles: %{claude: claude, codex: [], antigravity: [], grok: []}})
  end

  defp profile_row(view, name) do
    [id] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#profiles-claude [data-profile-row]:has([data-profile='#{name}'])")
      |> LazyHTML.attribute("id")

    id
  end

  # What the .RowMenu hook sends for a right click on a row, or a tap on its
  # button (`opener`).
  defp open_menu(view, row, opener \\ nil) do
    params = %{"row" => row, "opener" => opener, "x" => 40, "y" => 60}
    view |> element("#profiles-claude-menus") |> render_hook("ctx_open", params)
  end

  @tag spec: "ontic.web.shell.req.instances_profiles"
  test "harness cards show sign-in, headroom, domain, missing profiles, and inline note across disable toggle",
       %{conn: conn, fresh: fresh} do
    catalog!(["work", "k3", fresh])
    {:ok, view, _html} = live(conn, ~p"/instances?tab=profiles")
    render_async(view)

    assert has_element?(view, "#settings-nav-profiles[aria-current=page]")
    assert has_element?(view, "#profiles-claude h2 [data-harness=claude]")
    assert has_element?(view, "#profiles-codex")

    row = "#profiles-claude ##{profile_row(view, "work")}"
    assert has_element?(view, row <> " [data-profile=work]", "work")
    assert has_element?(view, row <> " [data-domain=work]")
    assert has_element?(view, row <> " [role=radio][aria-checked=true]", "Work")
    assert has_element?(view, row <> "-signin", "Signed in")

    assert has_element?(
             view,
             row <> "-week[href='/usage#usage-claude-776f726b']",
             "54%"
           )

    assert has_element?(view, "##{profile_row(view, "k3")}-signin", "Not signed in")
    assert has_element?(view, "#profiles-claude-missing", "Not on this machine")
    assert has_element?(view, "#profiles-claude-missing [data-row-menu]", "personal")

    fresh_row = "#" <> profile_row(view, fresh)
    view |> form(fresh_row <> "-note", %{note: "Free tier"}) |> render_submit()
    view |> element(fresh_row <> "-toggle", "Disable") |> render_click()
    assert has_element?(view, fresh_row, "Disabled")
    assert has_element?(view, fresh_row <> "-text[value='Free tier']")
    view |> element(fresh_row <> "-toggle", "Enable") |> render_click()
    assert has_element?(view, fresh_row <> "-toggle", "Disable")

    assert %{note: "Free tier", disabled: false} =
             Domains.snapshot(nil).settings[{:claude, fresh}]
  end

  @tag spec: ["ontic.web.shell.req.instances_profiles", "ontic.web.shell.req.row_menus"]
  test "a profile's menu marks it for personal or work at once, and back to Work has Undo",
       %{
         conn: conn,
         fresh: fresh
       } do
    catalog!([fresh])
    {:ok, view, _html} = live(conn, ~p"/instances?tab=profiles")
    render_async(view)
    row = profile_row(view, fresh)
    refute has_element?(view, "#profile-ctx-menu")

    open_menu(view, row, row <> "-more")
    assert has_element?(view, "#profile-ctx-menu[data-opener='#{row}-more']")
    assert has_element?(view, "#profile-ctx-usage[href^='/usage#usage-claude-']")
    assert has_element?(view, "#profile-ctx-copy[data-copy-menu='#{fresh}']", "Copy name")
    refute has_element?(view, "#profile-ctx-work")

    view |> element("#profile-ctx-personal", "Use for personal") |> render_click()
    assert Domains.domain_of({:claude, fresh}) == :personal
    assert has_element?(view, "##{row} [data-domain=personal]")

    open_menu(view, row)
    view |> element("#profile-ctx-work", "Use for work") |> render_click()
    assert Domains.domain_of({:claude, fresh}) == :work
    assert has_element?(view, "#profile-undo-toast", "#{fresh} is work now.")

    view |> element("#profile-undo-toast-undo") |> render_click()
    assert Domains.domain_of({:claude, fresh}) == :personal
    refute has_element?(view, "#profile-undo-toast")
  end

  @tag spec: ["ontic.web.shell.req.instances_profiles", "ontic.web.shell.req.usage_page"]
  test "profiles whose names differ by punctuation have distinct Usage links and limit menus", %{
    conn: conn
  } do
    profiles = ~w(team-a team.a)
    catalog!(profiles)
    fixture = Path.join(Ontic.TestTmp.dir!("profile-usage-links"), "windows.json")

    windows =
      for profile <- profiles do
        %{
          tool: "claude",
          profile: profile,
          window: "7d",
          limit: "default",
          state: "ok",
          used_percent: 93,
          elapsed_percent: 71,
          ends_at: "2031-01-01T00:00:00Z"
        }
      end

    File.write!(fixture, Jason.encode!(windows))
    env = Keyword.fetch!(Ontic.Env.get(Ontic.Usage, []), :env)

    Ontic.TestEnv.put(Ontic.Usage,
      env: List.keystore(env, "FAKE_AGENT_USAGE_OUT", 0, {"FAKE_AGENT_USAGE_OUT", fixture})
    )

    {:ok, instances, _html} = live(conn, ~p"/instances?tab=profiles")
    render_async(instances)
    {:ok, usage, _html} = live(conn, ~p"/usage")
    render_async(usage)

    for profile <- profiles do
      row = profile_row(instances, profile)
      open_menu(instances, row)

      ["/usage#" <> anchor] =
        instances
        |> element("#profile-ctx-usage")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#profile-ctx-usage")
        |> LazyHTML.attribute("href")

      assert has_element?(instances, "##{row}-week[href='/usage##{anchor}']")
      assert has_element?(usage, "##{anchor} [data-profile='#{profile}']")
      assert Enum.count(LazyHTML.query(LazyHTML.from_fragment(render(usage)), "##{anchor}")) == 1

      closest = String.replace_prefix(anchor, "usage-", "usage-closest-") <> "-7d"
      assert has_element?(usage, "##{closest}[tabindex='0'] [data-profile='#{profile}']")

      usage |> element("#usage-menus") |> render_hook("ctx_open", %{"row" => closest})
      assert has_element?(usage, "#usage-ctx-menu [data-copy-menu='#{profile}']")
    end
  end

  @tag spec: "ontic.web.shell.req.instances_profiles"
  test "a login with no mark is named, with its mark offered, only while a link serves one domain",
       %{conn: conn, fresh: fresh} do
    Ontic.FleetStub.use_stub!()
    Ontic.FleetStub.peer!("annex", %{allowed_domains: [:work, :personal]})
    catalog!(["work", fresh])
    {:ok, view, _html} = live(conn, ~p"/instances?tab=profiles")
    render_async(view)
    refute has_element?(view, "#unmarked-logins")

    link = fn fields ->
      Ontic.FleetStub.peer!("annex", fields)

      Phoenix.PubSub.broadcast(
        Ontic.PubSub,
        Ontic.Fleet.Peer.topic(),
        {:fleet_changed, "annex", :status}
      )
    end

    link.(%{allowed_domains: [:work], enabled: false})
    refute has_element?(view, "#unmarked-logins")
    link.(%{allowed_domains: [:work], may_call_here: false})
    refute has_element?(view, "#unmarked-logins")
    link.(%{allowed_domains: [:personal]})
    assert has_element?(view, "#unmarked-logins-why", "annex gets personal only")
    link.(%{allowed_domains: [:work]})
    assert has_element?(view, "#unmarked-logins-title", "1 login has no mark")
    assert has_element?(view, "#unmarked-logins-why", "annex gets work only")

    login = "#unmarked-claude-" <> Base.encode16(fresh, case: :lower)
    assert has_element?(view, login, fresh)
    refute has_element?(view, login <> " [aria-checked=true]")

    # Work is a mark too: the login is asked for once, whichever it is.
    view |> element(login <> "-domain-work") |> render_click()
    assert Domains.mapped?({:claude, fresh})
    refute has_element?(view, "#unmarked-logins")
  end

  @tag spec: "ontic.web.shell.req.instances_profiles"
  test "a work-only host marks a profile personal too, and Add a profile generates sanitized harness commands",
       %{conn: conn, fresh: fresh} do
    Ontic.TestEnv.put(Instances.Config,
      id: Ecto.UUID.generate(),
      domains: [:work],
      seed_set: :work,
      enabled_harnesses: [:claude]
    )

    catalog!([fresh])
    {:ok, view, _html} = live(conn, ~p"/instances?tab=profiles")
    render_async(view)

    assert has_element?(view, "#profiles-work-only", "This machine serves work only.")
    refute has_element?(view, "#profiles-codex [data-profile-row]")
    open_menu(view, profile_row(view, fresh))
    assert has_element?(view, "#profile-ctx-menu")
    view |> element("#profile-ctx-personal") |> render_click()
    assert Domains.domain_of({:claude, fresh}) == :personal

    view |> element("#add-profile") |> render_click()
    assert has_element?(view, "#add-profile-sheet[data-state=open]")
    view |> form("#add-profile-form", %{name: "work2"}) |> render_change()

    assert has_element?(
             view,
             "#add-profile-commands-0-copy[data-copy='claude-profile create work2']"
           )

    view |> form("#add-profile-form", %{name: "Bad Name; rm"}) |> render_change()
    assert has_element?(view, "#add-profile-commands-0", "claude-profile create <name>")
    render_click(view, "close-add-profile", %{})
    refute has_element?(view, "#add-profile-sheet")
  end

  @tag spec: "ontic.domains.antigravity_login"
  test "Antigravity that stayed Personal on a work-only host says why, and one tap makes it Work",
       %{conn: conn} do
    Ontic.TestEnv.put(Instances.Config,
      id: Ecto.UUID.generate(),
      domains: [:work],
      seed_set: :work,
      enabled_harnesses: [:claude, :antigravity]
    )

    HostCatalog.put_for_test(%{
      profiles: %{claude: ["default"], codex: [], antigravity: ["default"], grok: []}
    })

    {:ok, view, _html} = live(conn, ~p"/instances?tab=profiles")
    render_async(view)
    login = "#profile-antigravity-64656661756c74"
    assert has_element?(view, login <> "-kept", "This machine still holds something personal")
    view |> element(login <> "-make-work") |> render_click()
    assert Domains.domain_of({:antigravity, "default"}) == :work
    refute has_element?(view, login <> "-kept")
  end
end
