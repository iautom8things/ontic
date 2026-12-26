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

  @tag spec: [
         "ontic.web.shell.req.settings_page",
         "ontic.web.shell.req.more_sheet",
         "ontic.web.shell.req.instances_page"
       ]
  test "each settings page keeps its route, its side nav and one lit entry", %{conn: conn} do
    Ontic.TestEnv.put(Ontic.Usage, bin: "no-such-agent-usage")
    keys = Enum.map(Nav.settings(), & &1.key)

    assert keys ==
             ~w(preferences profiles mcp skills domains look instances usage sessions updates)a

    for page <- Nav.settings() do
      {:ok, view, _html} = live(conn, page.path)

      assert ids(view, "#settings-nav a[id^=settings-nav-]") ==
               Enum.map(keys, &"settings-nav-#{&1}")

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
