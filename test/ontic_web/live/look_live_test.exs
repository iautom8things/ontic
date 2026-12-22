defmodule OnticWeb.LookLiveTest do
  # async: false -- mutates the global Look.Cache persistent_term table
  use OnticWeb.ConnCase, async: false

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.Look
  alias Ontic.Look.{Cache, Seed, Version}

  @colors Enum.map(Seed.tokens(), & &1.name) ++ ~w(turn-press ink-press track glass)
  @color_utility ~r/^(?:[\w-]+:)*(?:bg|text|border(?:-[trblxy])?|ring|inset-ring|outline|fill|stroke|divide|decoration)-(.+)$/

  setup :register_and_log_in_owner

  setup do
    for item <- Ontic.Pending.list_open(DateTime.utc_now()) do
      {:ok, _} = Ontic.Pending.settle(:owner, item.id)
    end

    # The cache is global; put back the committed look once the sandbox is gone.
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.unboxed_run(Ontic.Repo, &Cache.refresh/0) end)
    :ok
  end

  @tag spec: ["ontic.web.shell.req.settings_page", "ontic.web.shell.req.stamps"]
  test "all manual day combinations pass the floors and preserve night through Undo and Restore",
       %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/look")

    assert [{"day", [%{key: "ontic", active: true} | _]} | _] =
             Ontic.Look.Day.options(Look.tokens())

    assert has_element?(view, "#look-day[role=radiogroup] #look-day-ontic[role=radio]")
    view |> element("#look-day-ontic") |> render_click()
    refute has_element?(view, "#toast-error")
    night = Map.new(Look.tokens(), &{&1.name, &1.dark})
    view |> element("#look-day-paper") |> render_click()
    assert has_element?(view, "#look-day-paper[aria-checked=true]")
    view |> element("#look-text-contrast") |> render_click()
    assert has_element?(view, "#look-text-contrast[aria-checked=true]")
    assert has_element?(view, "#look-paper-paper[aria-checked=true]")
    view |> element("#undo-3") |> render_click()
    assert has_element?(view, "#look-day-paper[aria-checked=true]")
    view |> element("#restore-1") |> render_click()
    assert has_element?(view, "#look-day-ontic[aria-checked=true]")

    for paper <- ~w(contrast paper ontic), text <- ~w(contrast ontic paper) do
      view |> element("#look-paper-#{paper}") |> render_click()
      view |> element("#look-text-#{text}") |> render_click()
      assert has_element?(view, "#look-paper-#{paper}[aria-checked=true]")
      assert has_element?(view, "#look-text-#{text}[aria-checked=true]")
      tokens = Look.tokens()
      assert Ontic.Look.Pairs.check(Ontic.Look.Pairs.values(tokens), :all) == []
      assert Map.new(tokens, &{&1.name, &1.dark}) == night
    end
  end

  defp set!(changes, at) do
    {:ok, %{version: version}} = Look.set(:owner, changes, "a change", at)
    version
  end

  defp unsafe_colors(classes) do
    for class <- classes,
        [_, value] <- [Regex.run(@color_utility, class)],
        value in @colors,
        not String.starts_with?(value, "safe-"),
        do: class
  end

  defp classes(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.flat_map(&[&1 | Enum.to_list(LazyHTML.query(&1, "[class]"))])
    |> Enum.flat_map(&LazyHTML.attribute(&1, "class"))
    |> Enum.flat_map(&String.split/1)
  end

  @tag spec: "ontic.look.req.look_page"
  test "/look shows every group with swatches and both values, the glyphs, the palette, the silhouettes and History",
       %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/look")

    for group <- ~w(color type space motion kinds agents),
        do: assert(has_element?(view, "#look-values #group-#{group}"))

    assert has_element?(view, "#token-canvas", "Day #FFFFFF")
    assert has_element?(view, "#token-canvas", "Night #1F1D1B")
    assert has_element?(view, "#token-canvas i[style='background: #FFFFFF']")
    assert has_element?(view, "#token-spacing", "Both 4px")

    for kind <- ~w(person decision ticket artifact source note),
        do: assert(has_element?(view, "#look-kinds svg[data-kind=#{kind}]"))

    for n <- 1..8, do: assert(has_element?(view, "#group-agents #token-agent-#{n}"))

    silhouettes =
      view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#look-silhouettes li")

    assert Enum.count(silhouettes) == 12

    assert has_element?(view, "#look-history #version-1", "Starting look")
    assert has_element?(view, "#look-page #look-every-value[aria-expanded=false]")
    assert has_element?(view, "#look-page #look-values.hidden")
    refute has_element?(view, "#look-page textarea")

    view |> form("#look-value-search", query: "ref-fill") |> render_change()
    assert has_element?(view, "#token-ref-fill")
    refute has_element?(view, "#token-canvas")

    assert {:ok, home, _html} =
             view |> element("#look-ask") |> render_click() |> follow_redirect(conn)

    assert has_element?(home, "#home-lamp")
  end

  @tag spec: "ontic.look.req.look_page"
  test "History: Undo on the newest, Restore on older ones, and Replaced by vM until vM is undone",
       %{conn: conn} do
    v2 = set!([%{token: "kind-person", light: "oklch(0.56 0.12 303)"}], 1)
    set!([%{token: "kind-person", light: "oklch(0.56 0.12 310)"}], 2)
    Cache.refresh()
    {:ok, view, _html} = live(conn, ~p"/look")

    assert has_element?(view, "#undo-3:not([disabled])")
    refute has_element?(view, "#restore-3")
    assert has_element?(view, "#version-2-status", "Replaced by v3")
    assert has_element?(view, "#undo-2[disabled]")
    assert has_element?(view, "#restore-2", "Restore v2")
    assert has_element?(view, "#restore-1", "Restore v1")
    refute has_element?(view, "#undo-1")

    view |> element("#undo-3") |> render_click()

    assert Look.version() == 4
    assert %Version{undoes: 3} = Look.get_version(4)
    assert has_element?(view, "#version-2-status", "In effect")
    assert has_element?(view, "#undo-2:not([disabled])")
    assert has_element?(view, "#toast-info", "Undid v3. Undo v4 to bring it back.")
    assert has_element?(view, "#version-4-what", "Undid v3")
    assert Look.replaced_by([v2]) == %{2 => nil}
    assert OnticWeb.LookLive.status(nil) == "In effect"
    assert OnticWeb.LookLive.status(3) == "Replaced by v3"
  end

  @tag spec: ["ontic.look.req.default_look_recovery", "ontic.look.req.safe_scope_controls"]
  test "?look=default renders the seed on safe controls, writes nothing and links back without the flag",
       %{conn: conn} do
    set!([%{token: "canvas", light: "#FBFAF8"}], 1)
    Cache.refresh()

    {:ok, view, _html} = live(conn, ~p"/look?look=default")

    assert Look.version() == 2
    assert view |> element("style#ontic-look") |> render() =~ "--o-canvas:#FFFFFF;"
    assert has_element?(view, "#look-default-banner #look-default-back[href='/look']")
    assert Seed.get("canvas").light == "#FFFFFF"

    for selector <- ["#restore-1", "#undo-2", "#look-default-banner", "#look-default-link"] do
      assert unsafe_colors(classes(view, selector)) == [], selector
    end

    # The banner takes its own height, so it never covers the page head.
    [classes] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#look-default")
      |> LazyHTML.attribute("class")

    refute "h-0" in String.split(classes)

    {:ok, current, _html} = live(conn, ~p"/look")
    assert current |> element("style#ontic-look") |> render() =~ "--o-canvas:#FBFAF8;"
    refute has_element?(current, "#look-default-banner")
  end
end
