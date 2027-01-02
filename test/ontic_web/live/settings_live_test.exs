defmodule OnticWeb.SettingsLiveTest do
  # /settings and the side nav every settings page sits beside
  # (ontic.web.shell.req.settings_page), the preferences all three places
  # share (ontic.web.shell.req.preferences), and the skills folder.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 1]

  alias OnticWeb.Nav

  setup :register_and_log_in_owner

  @tag spec: ["ontic.web.shell.req.settings_page", "ontic.platform.versioned_settings"]
  test "the limits save together and a stale form cannot undo a raise", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")
    {:ok, stale, _} = live(conn, ~p"/settings")

    for {group, keys} <- [
          {"concurrency", ~w(helper_cap helper_max council_max thread_open_cap worker_cap)},
          {"automation", ~w(watch_per_target_cap watch_daily_cap house_daily_cap)},
          {"storage", ~w(session_idle_minutes session_hang_minutes outbox_max_queued)}
        ],
        key <- keys do
      range = Ontic.Settings.Schema.limits()[key]
      assert has_element?(view, "#limits_#{key}[aria-describedby='range-#{key}']")

      hint =
        view
        |> element("#range-#{key}")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.text()

      words =
        cond do
          range.first == 0 -> "0 is no limit. Most today: 0"
          range.last in [2_147_483_647, div(4_294_967_295, 60_000)] -> "#{range.first} or more"
          true -> "Up to #{range.last}"
        end

      assert String.replace(hint, ",", "") =~ words
      refute hint =~ "2,147,483,647"

      assert has_element?(
               view,
               "#limits-#{group} #limits_#{key}[value='#{Ontic.Settings.Schema.defaults()[key]}']"
             )
    end

    for bad <- ["0", "-1", "1.5"] do
      view |> form("#limits", limits: %{helper_cap: bad, worker_cap: "7"}) |> render_submit()
      assert has_element?(view, "#limits [role=alert]")
      assert Ontic.Helpers.cap() == 20
      assert Ontic.Workers.cap() == 8
    end

    view
    |> form("#limits", limits: %{helper_cap: "8", worker_cap: "7"})
    |> render_submit()

    assert Ontic.Helpers.cap() == 8
    assert Ontic.Workers.cap() == 7
    stale |> form("#limits", limits: %{helper_cap: "6"}) |> render_submit()
    assert has_element?(stale, "#limits [role=alert]")
    {:ok, fresh, _} = live(conn, ~p"/settings")
    assert has_element?(fresh, "#limits_helper_cap[value='8']")
  end

  @tag spec: ["ontic.web.shell.req.preferences", "ontic.web.shell.req.stamps"]
  test "a device follows its browser until it saves a valid zone", %{conn: conn} do
    conn = put_connect_params(conn, %{"clock" => "12", "browser_zone" => "Asia/Tokyo"})
    {:ok, view, _} = live(conn, ~p"/settings")
    assert has_element?(view, "#settings-clock-toggle[aria-checked=true]")
    assert has_element?(view, "#settings-preferences", "Asia/Tokyo")
    view |> form("#display-zone", zone: "Bad/Zone") |> render_submit()
    assert has_element?(view, "#display-zone [role=alert].text-stuck-ink")
    view |> form("#display-zone", zone: "Europe/Paris") |> render_submit()
    assert_push_event(view, "display-zone", %{zone: "Europe/Paris"})
    refute has_element?(view, "#display-zone [role=alert]")
    view |> form("#display-zone", zone: "") |> render_submit()
    assert_push_event(view, "display-zone", %{zone: ""})
  end

  defp ids(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.attribute("id")
  end

  @tag spec: "ontic.platform.kept_on_disk"
  test "what is kept on the disk stands there with its sizes", %{conn: conn} do
    json = %{
      "database" => 2_400_000_000,
      "transcripts" => 5_100_000_000,
      "conversations" => 812,
      "oldest" => "2025-11-28T08:00:00Z",
      "backups" => 900_000_000,
      "nights" => 14,
      "keep" => 14,
      "free" => 120_000_000_000
    }

    name = :"kept-#{System.unique_integer()}"

    start_supervised!(
      {Ontic.Ops.Kept, name: name, read: fn -> Ontic.Ops.Kept.from_json(json) end}
    )

    Ontic.TestEnv.put(Ontic.Ops.Kept, server: name)

    {:ok, view, _} = live(conn, ~p"/settings")
    render_async(view)
    assert has_element?(view, "#kept-database-toggle", "2.4 GB")
    assert has_element?(view, "#kept-database", "are deleted 30 days after you asked")
    assert has_element?(view, "#kept-transcripts-toggle", "The oldest is from Nov 28")
    assert has_element?(view, "#kept-transcripts.hidden", "812 conversations")
    assert has_element?(view, "#kept-backups-toggle", "No nightly backup yet")
    assert has_element?(view, "#kept-backups", "Ontic keeps the newest 14. There are 14 now.")
    assert has_element?(view, "#kept-free", "120.0 GB free")

    assert render(view) =~ "Ontic never shortens, rewrites or deletes what your agents wrote."
  end

  @tag spec: "ontic.web.shell.req.settings_page"
  test "narrow windows lead with the settings pages and end with Log out", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/settings")

    assert ids(view, "#settings-list a") ==
             for(
               page <- Nav.settings(),
               page.key != :preferences,
               do: "settings-list-#{page.key}"
             )

    assert ids(
             view,
             "#settings-list, #settings-page h2, #settings-version, #settings-list-logout"
           ) ==
             ~w(settings-list preferences-h limits-h servers-h kept-h settings-version settings-list-logout)

    assert has_element?(view, ~s(#settings-list[class~="panel:hidden"]))
    assert has_element?(view, ~s(#settings-nav.hidden[class~="panel:grid"]))

    assert has_element?(
             view,
             ~s([class~="panel:hidden"] > #settings-list-logout[href="/logout"][data-method=delete]),
             "Log out"
           )

    assert has_element?(view, ~s(#limits[class~="@container"] [class~="@sm:grid-cols-2"]))
    assert has_element?(view, "#limits-concurrency", "Council members count as helpers")
    assert has_element?(view, "#limits-automation", "Ontic logs extra timers")
    assert has_element?(view, "#limits-automation", "They check again within five minutes")
  end

  @tag spec: "ontic.web.shell.req.preferences"
  test "only the gear shortens help and it still explains a disabled switch", %{conn: conn} do
    Ontic.TestEnv.put(Ontic.Host.Editors, available: [])
    {:ok, view, _} = live(conn, ~p"/settings")
    view |> element("#rail-settings") |> render_click()
    view |> element("#tab-more") |> render_click()

    for group <- ~w(rail more settings) do
      for label <- ["Theme", "Activity", "12-hour clock", "Keep threads in place", "Alert me"] do
        assert has_element?(view, "##{group}-preferences p.font-semibold.text-ink", label)
      end

      refute has_element?(view, "##{group}-preferences [id$=editor-menu]")
    end

    for help <- [
          "Quiet folds",
          "Rows hold their place while agents work. Off brings what needs you to the top.",
          "Your browser asks once"
        ] do
      assert has_element?(view, "#settings-preferences .text-graphite", help)
      assert has_element?(view, "#more-preferences .text-graphite", help)
      refute has_element?(view, "#rail-preferences", help)
    end

    view |> element("#alerts") |> render_hook("alerts_permission", %{"permission" => "denied"})
    assert has_element?(view, "#rail-preferences #alerts-switch[disabled]")
    assert has_element?(view, "#rail-preferences", "Notifications are blocked")
  end

  @tag spec: "ontic.web.shell.req.preferences"
  test "the editor menu keeps the selected name between the icon and chevron", %{conn: conn} do
    Ontic.TestEnv.put(Ontic.Host.Editors,
      available: [%{id: "zed"}, %{id: "code"}],
      preferred: "code",
      on_set_preferred: fn _ -> :ok end
    )

    {:ok, view, _} = live(conn, ~p"/settings")
    view |> element("#rail-settings") |> render_click()
    view |> element("#tab-more") |> render_click()

    for prefix <- ["", "more-", "settings-"] do
      button = "##{prefix}editor-menu-button.border-edge"

      assert has_element?(
               view,
               "#{button} .hero-code-bracket-micro + .min-w-0.truncate",
               "VS Code"
             )

      assert has_element?(view, "#{button} .truncate + .hero-chevron-down-micro.shrink-0")
      assert has_element?(view, "##{prefix}editor-code[aria-checked=true]")
    end

    help = "Opens folders and diffs on this machine."
    assert has_element?(view, "#settings-preferences", help)
    assert has_element?(view, "#more-preferences", help)
    refute has_element?(view, "#rail-preferences", help)

    view |> element("#editor-zed") |> render_click()
    assert has_element?(view, "#settings-editor-zed[aria-checked=true]")
    assert has_element?(view, "#more-editor-menu-button", "Zed")
  end

  @tag spec: "ontic.look.req.look_page"
  test "Look replaces the loading message with theme choices and recovery", %{conn: conn} do
    conn = get(conn, ~p"/look")
    html = html_response(conn, 200) |> LazyHTML.from_document()
    loading = LazyHTML.query(html, "#look-page [role=status]")
    assert LazyHTML.text(loading) =~ "Loading themes"
    assert Enum.any?(LazyHTML.query(loading, "[data-spinner]"))

    {:ok, view, _} = live(conn)
    refute has_element?(view, "#look-page [role=status]", "Loading themes")
    assert has_element?(view, "#look-day-colors [role=radio][aria-checked=true]")
    assert has_element?(view, "#look-night #night-cards [role=radio][aria-checked=true]")
    assert has_element?(view, "#look-default-link[href='/look?look=default']")
    assert has_element?(view, "#look-specimen")
    assert has_element?(view, "#look-history #version-1")
  end

  @tag spec: [
         "ontic.web.shell.req.settings_page",
         "ontic.web.shell.req.more_sheet",
         "ontic.web.shell.req.instances_page"
       ]
  test "each settings page keeps its route, its side nav and one lit entry", %{conn: conn} do
    Ontic.TestEnv.put(Ontic.Usage, bin: "no-such-agent-usage")
    keys = Enum.map(Nav.settings(), & &1.key)

    assert keys ==
             ~w(preferences safety shortcuts devices services profiles mcp skills domains look instances usage sessions updates)a

    for page <- Nav.settings() do
      {:ok, view, _html} = live(conn, page.path)

      assert ids(view, "#settings-nav a") ==
               Enum.map(keys, &"settings-nav-#{&1}") ++ ["settings-logout"]

      assert ids(view, "#settings-nav [aria-current=page]") == ["settings-nav-#{page.key}"]
      assert has_element?(view, "#settings-nav-#{page.key} .#{page.icon_mini}")
      assert ids(view, "#rail [aria-current=page]") == ["rail-settings"]
      assert ids(view, "#more-sheet nav [aria-current=page]") == ["more-settings"]
      assert has_element?(view, "[data-page=work] [data-page-body] > #page-head h1")

      # The phone has no side nav, so each page leads back to Settings.
      if page.key != :preferences do
        assert has_element?(view, "#page-head h1", page.label)
        assert has_element?(view, "#crumbs a[href='/settings']", "Settings")
      end
    end
  end

  @tag spec: "ontic.web.shell.req.preferences"
  test "More and the rail's popover hold the same controls, and a switch moves both", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/workers")

    # Neither is in the page at rest.
    refute has_element?(view, "#rail-preferences")
    refute has_element?(view, "#more-preferences *")

    view |> element("#rail-settings") |> render_click()
    view |> element("#tab-more") |> render_click()

    controls = fn group ->
      for id <- ids(view, "#{group} [role=switch], #{group} [role=radiogroup]"),
          do: String.replace_prefix(id, "more-", "")
    end

    assert length(controls.("#rail-preferences")) == 6
    assert controls.("#rail-preferences") == controls.("#more-preferences")
    assert has_element?(view, "#more-schedules[href='/schedules']")

    # Appearance names what is set and holds the three controls behind it.
    for prefix <- ["", "more-"] do
      assert has_element?(view, "##{prefix}appearance[aria-expanded=false]", "Ontic · 12-hour")
      inside = "##{prefix}appearance-choices.hidden"

      for id <- ~w(theme-segment night-look clock-toggle),
          do: assert(has_element?(view, "#{inside} ##{prefix}#{id}"))

      for id <- ~w(alerts-switch activity-segment rail-mode-toggle),
          do: refute(has_element?(view, "#{inside} ##{prefix}#{id}"))
    end

    assert hd(controls.("#rail-preferences")) == "alerts-switch"

    for prefix <- ["", "more-"],
        do: assert(has_element?(view, "##{prefix}alerts-open[data-intent=secondary]"))

    # The inbox is the default; keeping threads in place is a choice.
    assert has_element?(view, "#rail[data-mode=flow]")
    view |> element("#more-rail-mode-toggle") |> render_click()
    assert has_element?(view, "#rail[data-mode=fixed]")
    assert has_element?(view, "#rail-mode-toggle[aria-checked=true]")
    assert has_element?(view, "#more-rail-mode-toggle[aria-checked=true]")
    assert OnticWeb.Preferences.render(%{id: "prefs-lazy", shown?: false})
  end

  @tag spec: ["ontic.web.shell.req.domain_focus", "ontic.web.shell.req.domain_switch"]
  test "the rail head and phone More share domain and space focus", %{conn: conn} do
    {:ok, space} = Ontic.Spaces.create(:work, "Search")
    {:ok, view, _html} = live(conn, ~p"/workers")
    strips = ~w(domain-switch more-domain-focus)

    view |> element("#rail-head #domain-switch-space-#{space.slug}") |> render_click()
    view |> element("#tab-more") |> render_click()

    assert eventually(fn ->
             Enum.all?(
               strips,
               &has_element?(view, "##{&1}-space-#{space.slug}[aria-checked=true]")
             )
           end)

    view |> element("#more-domain-focus-personal") |> render_click()

    assert eventually(fn ->
             Enum.all?(strips, &has_element?(view, "##{&1}-personal[aria-checked=true]"))
           end)
  end
end
