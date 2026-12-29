defmodule OnticWeb.ShellTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest

  alias Ontic.Look.Seed
  alias OnticWeb.{CoreComponents, ShellComponents}
  alias OnticWeb.Plugs.ThemeCookie

  @tag spec: "ontic.web.shell.req.domain_switch", capture_log: true
  test "a failed parallel session query clears the waiting counts and leaves the caller running" do
    Ontic.TestEnv.put(:parallel_reads, true)
    assert Ontic.Repo.parallel_reads?()

    row = %Ontic.Attention.Row{
      id: "hold",
      group: :allow,
      kind: :tool_hold,
      source: :ontic,
      title: "Allow",
      data: %{hold: %{kind: :cross_domain, session_id: "invalid-uuid"}}
    }

    assert_raise Ecto.Query.CastError, fn -> OnticWeb.DomainFocus.waiting_by([row]) end

    state = %Ontic.Attention{rows: [row], count: 1}
    assert OnticWeb.Live.Shell.waiting_by(state) == %{}

    valid = put_in(row.data.hold.session_id, Ecto.UUID.generate())
    assert %{all: 1} = OnticWeb.Live.Shell.waiting_by(%{state | rows: [valid]})
  end

  # Color utilities: a class whose value names a look color.
  @colors Enum.map(Seed.tokens(), & &1.name) ++ ~w(turn-press ink-press track glass)
  @color_utility ~r/^(?:[\w-]+:)*(?:bg|text|border(?:-[trblxy])?|ring|inset-ring|outline|fill|stroke|divide|decoration)-(.+)$/

  defp classes(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.flat_map(fn node ->
      [node | Enum.to_list(LazyHTML.query(node, "[class]"))]
    end)
    |> Enum.flat_map(&LazyHTML.attribute(&1, "class"))
    |> Enum.flat_map(&String.split/1)
  end

  # The color classes in `classes` that read a look token outside --o-safe-*.
  def unsafe_colors(classes) do
    for class <- classes,
        [_, value] <- [Regex.run(@color_utility, class)],
        value in @colors,
        not String.starts_with?(value, "safe-"),
        do: class
  end

  defp button_html(intent, label) do
    assigns = %{intent: intent, label: label}

    rendered_to_string(~H"""
    <CoreComponents.button intent={@intent}>{@label}</CoreComponents.button>
    """)
  end

  # The button sweep: at most one ink button, and every turn button is an
  # Approve, Allow once or Thumbs up control.
  def sweep(html) do
    document = LazyHTML.from_document(html)
    ink = document |> LazyHTML.query("[data-kind=ink]") |> Enum.count()

    turns =
      document
      |> LazyHTML.query("[data-kind=turn]")
      |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
      |> Enum.reject(&String.match?(&1, ~r/^(Approve|Allow once|Thumbs up)\b/))

    cond do
      ink > 1 -> {:error, "#{ink} ink buttons"}
      turns != [] -> {:error, "turn buttons #{inspect(turns)}"}
      true -> :ok
    end
  end

  # The JS commands an element's phx-click (or another binding) runs.
  defp js_ops(view, selector, binding \\ "phx-click") do
    [ops] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(selector)
      |> LazyHTML.attribute(binding)

    Jason.decode!(ops)
  end

  @tag spec: ["ontic.web.threads.req.thread_lists", "ontic.web.threads.req.one_socket"]
  test "a rail thread row is #thread-row-<slug>; inside a thread it and #nav-home patch, elsewhere they navigate" do
    row = %{
      slug: "triage-pm",
      label: "Triage PM",
      sub: "Idle",
      path: "/chat/triage-pm",
      mark: %{shape: 7, hue: 5},
      presence: :idle
    }

    rail = fn active ->
      (&ShellComponents.rail/1)
      |> render_component(nav_active: active, threads: %{"quiet" => [row]})
      |> LazyHTML.from_fragment()
    end

    link = fn rail, id, attr ->
      rail |> LazyHTML.query("#" <> id) |> LazyHTML.attribute(attr)
    end

    for active <- [:home, {:thread, "triage-pm"}] do
      in_thread = rail.(active)
      assert link.(in_thread, "thread-row-triage-pm", "href") == ["/chat/triage-pm"]
      assert link.(in_thread, "thread-row-triage-pm", "data-phx-link") == ["patch"]
      assert link.(in_thread, "nav-home", "data-phx-link") == ["patch"]
    end

    on_row = rail.({:thread, "triage-pm"})
    assert link.(on_row, "thread-row-triage-pm", "aria-current") == ["page"]
    assert link.(on_row, "nav-home", "aria-current") == []

    elsewhere = rail.(:look)
    assert link.(elsewhere, "thread-row-triage-pm", "data-phx-link") == ["redirect"]
    assert link.(elsewhere, "nav-home", "data-phx-link") == ["redirect"]
  end

  describe "signed in" do
    setup :register_and_log_in_owner

    # Direct writes: nobody announces them, so only the page's own read can find them.
    @tag spec: "ontic.web.shell.req.live_rail"
    test "a page and Home show the threads as last read, and then as they are now", %{conn: conn} do
      Ontic.TestEnv.put(:shell_cache_enabled, true)
      Ontic.ToolsHelpers.seed!()
      pm = Ontic.Agents.get("triage-pm")

      {:ok, thread} =
        Ontic.Threads.create_standalone(%{agent: pm, title: "Morning desk"}, by: :owner)

      # A page that still reads the threads would read the new title for all of them, so the
      # open pages end their reads first.
      rename = fn title, open ->
        for view <- open do
          assert Ontic.RuntimeCase.eventually(fn ->
                   :sys.get_state(view.pid).socket.private[:ontic_threads] == nil
                 end)
        end

        Ontic.Repo.update_all(Ontic.Threads.Thread, set: [title: title])
        OnticWeb.ShellCache.invalidate()
      end

      row? = &has_element?(&1, "#thread-row-#{thread.id}", &2)

      soon = fn view, title ->
        assert Ontic.RuntimeCase.eventually(fn -> render_async(view) && row?.(view, title) end)
      end

      {:ok, first, _html} = live(conn, "/prs")
      assert row?.(first, "Morning desk")

      rename.("Midday desk", [first])
      {:ok, second, html} = live(conn, "/prs")
      assert html =~ "Morning desk"
      refute html =~ "Midday desk"

      {:ok, view, _html} = live(conn, "/chat/triage-pm")
      soon.(view, "Midday desk")

      # The page as the move answers it. The new read lands in it soon after.
      rename.("Night desk", [first, second, view])
      html = render_patch(view, "/")
      assert html =~ "Midday desk"
      refute html =~ "Night desk"
      assert has_element?(view, "#home-lead")
      soon.(view, "Night desk")
    end

    @tag spec: [
           "ontic.web.shell.req.rail",
           "ontic.web.shell.req.settings_page",
           "ontic.web.shell.req.navigation_history"
         ]
    test "Log out in Settings on /look lands on /login, and / then redirects to /login", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/look")

      assert has_element?(
               view,
               "#settings-nav #settings-logout[href='/logout'][data-method=delete]"
             )

      # On a phone it is in Settings alone, away from the buttons of the More sheet.
      refute has_element?(view, "#more-sheet [href='/logout']")

      signed_out = conn |> recycle() |> delete(~p"/logout")
      assert redirected_to(signed_out) == ~p"/login"
      assert signed_out |> recycle() |> get(~p"/") |> redirected_to() == ~p"/login"
    end

    @tag spec: [
           "ontic.web.shell.req.more_sheet",
           "ontic.web.shell.req.sheets_and_menus",
           "ontic.web.shell.req.phone_tabbar"
         ]
    test "More opens the shared sheet by its data-state, and an entry closes it, with no duration or inline display",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/look")

      # Surfaces.sheet/1 on the .Overlay hook, held by the browser and the
      # phone's alone; More and a page's Back to More are its triggers.
      assert has_element?(
               view,
               "section#more-sheet[role=dialog][phx-hook$=Overlay][data-state=closed][data-trigger='#tab-more, #page-back'].desk\\:hidden"
             )

      assert has_element?(view, "#more-sheet-scrim.layer-sheet")

      assert has_element?(
               view,
               "#tab-more[aria-haspopup=dialog][aria-controls=more-sheet][aria-expanded=false]"
             )

      open = js_ops(view, "#tab-more")

      # Opening it also asks for the preferences, which no page carries at rest.
      assert [
               ["set_attr", %{"attr" => ["data-state", "open"], "to" => "#more-sheet"}],
               ["push", %{"event" => "show", "target" => "#more-preferences"}]
             ] = open

      close = js_ops(view, "#more-agents")
      assert [["set_attr", %{"attr" => ["data-state", "closed"], "to" => "#more-sheet"}]] = close

      for [op, args] <- open ++ close do
        refute op in ~w(show hide toggle transition), "the sheet runs #{op}"
        refute Map.has_key?(args, "time"), "the sheet's #{op} carries a duration"
      end
    end

    @tag spec: [
           "ontic.web.shell.req.reconnect_banner",
           "ontic.look.req.default_look_recovery",
           "ontic.look.req.safe_scope_controls",
           "ontic.web.shell.req.document_title"
         ]
    test "the reconnect banner holds its three states on the safe tokens", %{conn: conn} do
      instance = ShellComponents.instance_name()

      for path <- [~p"/", ~p"/look"] do
        {:ok, view, _html} = live(conn, path)

        assert has_element?(view, "#reconnect[phx-hook=Reconnect] #reconnect-banner[hidden]")

        assert has_element?(
                 view,
                 "#reconnect-lost",
                 "Connection lost. Reconnecting to #{instance}."
               )

        assert has_element?(
                 view,
                 "#reconnect-still",
                 "Still reconnecting to #{instance}."
               )

        assert has_element?(
                 view,
                 "#reconnect-database",
                 "The database on #{instance} does not answer. Nothing can be saved until it is back."
               )

        send(view.pid, {:database, :gone})
        assert_push_event(view, "database", %{gone: true})
        send(view.pid, {:database, :back})
        assert_push_event(view, "database", %{gone: false})

        # The composer speaks for the draft; the banner says it once per page.
        refute has_element?(view, "#reconnect-still", "draft")

        assert has_element?(view, "#reconnect-back", "Reconnected at")
        assert has_element?(view, "#reconnect-try", "Try now")
        assert has_element?(view, "#reconnect-dismiss", "Dismiss")
        assert unsafe_colors(classes(view, "#reconnect-banner")) == []
      end
    end

    @tag spec: "ontic.web.shell.req.reconnect_banner"
    test "a stop tells the open pages, and an update that it can take longer", %{conn: conn} do
      state = Ontic.TestTmp.dir!("restarting")
      Ontic.TestEnv.put(Ontic.Paths, Keyword.put(Ontic.Env.fetch!(Ontic.Paths), :state, state))
      {:ok, view, _html} = live(conn, ~p"/")

      assert has_element?(
               view,
               "#reconnect-restarting",
               "Ontic is restarting on #{ShellComponents.instance_name()}. " <>
                 "Chats and workers stop now and go on after the start."
             )

      assert has_element?(
               view,
               "#reconnect-update[data-update][hidden]",
               "A large database takes longer."
             )

      OnticWeb.Restarting.announce()
      assert_push_event(view, "restarting", %{update: false})
      File.touch!(Ontic.Ops.Quiet.drain_file())
      OnticWeb.Restarting.announce()
      assert_push_event(view, "restarting", %{update: true})
    end

    @tag spec: ["ontic.web.shell.req.button_kinds", "ontic.web.shell.req.toast_undo"]
    test "the sweep passes /, /look and /login and fails a page with two ink buttons", %{
      conn: conn
    } do
      for path <- [~p"/", ~p"/look"] do
        assert conn |> get(path) |> html_response(200) |> sweep() == :ok, path
      end

      assert build_conn() |> get(~p"/login") |> html_response(200) |> sweep() == :ok

      assert {:error, "2 ink buttons"} =
               sweep(button_html(:primary, "Save") <> button_html(:primary, "Create"))

      assert {:error, _turns} = sweep(button_html(:irreversible, "Stop"))

      assert :ok =
               sweep(
                 button_html(:irreversible, "Approve delete") <> button_html(:primary, "Save")
               )
    end
  end

  @tag spec: ["ontic.web.shell.req.theme_cookie", "ontic.web.shell.req.home_screen_manifest"]
  test "the theme segment offers System, Light and Dark, and the server writes data-theme from the cookie" do
    conn = register_and_log_in_owner(%{conn: build_conn()}).conn

    for {cookie, data_theme} <- [
          {"dark", ["dark"]},
          {"light", ["light"]},
          {"system", []},
          {"neon", []}
        ] do
      document =
        conn
        |> put_req_cookie(ThemeCookie.cookie(), cookie)
        |> get(~p"/look")
        |> html_response(200)
        |> LazyHTML.from_document()

      assert document |> LazyHTML.query("html[data-theme]") |> LazyHTML.attribute("data-theme") ==
               data_theme

      assert document |> LazyHTML.query("script:not([src])") |> Enum.empty?()
    end

    # The segment lives in the rail's Settings popover, which renders once opened.
    {:ok, view, _html} = live(conn, ~p"/look")
    view |> element("#rail-settings") |> render_click()

    segment =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#rail-settings-sheet #theme-segment[phx-hook=ThemeSegment] [data-value]")

    assert LazyHTML.attribute(segment, "data-value") == ~w(system light dark)
    assert segment |> LazyHTML.text() =~ "System"
  end

  @tag spec: "ontic.web.shell.req.navigation_history"
  test "on the phone a page's bar names where Back goes, a tab root shows its title instead, and no history row renders" do
    conn = register_and_log_in_owner(%{conn: build_conn()}).conn

    for {path, title} <- [
          {~p"/workers", "Workers"},
          {~p"/projects", "Projects"},
          {~p"/threads", "Threads"}
        ] do
      {:ok, view, _html} = live(conn, path)
      assert has_element?(view, "#page-bar[data-root=true]", title)
      refute has_element?(view, "#page-back")
      refute has_element?(view, "#phone-history")
    end

    {:ok, usage, _html} = live(conn, ~p"/usage")

    assert has_element?(
             usage,
             "#page-bar[data-root=false] a#page-back[href='/settings']",
             "Settings"
           )

    assert has_element?(usage, "#page-bar #page-search[aria-controls=palette]")

    {:ok, agent, _html} = live(conn, ~p"/agents/triage-pm")
    assert has_element?(agent, "a#page-back[href='/agents']", "Agents")

    # A place the More sheet lists goes back to More, which Back opens. The
    # bar is a top band, so sheets and reveals clear it.
    {:ok, settings, _html} = live(conn, ~p"/settings")

    assert has_element?(
             settings,
             "#page-bar[data-band=top] button#page-back[aria-controls=more-sheet][aria-expanded=false]",
             "More"
           )

    # A tab filtered to one project goes back to that project.
    slug = "bar-#{System.unique_integer([:positive])}"

    {:ok, _} =
      Ontic.Projects.create(:owner, %{name: "Bar Garden", slug: slug, domain: :personal})

    {:ok, workers, _html} = live(conn, ~p"/workers?project=#{slug}")

    assert has_element?(
             workers,
             "#page-bar[data-root=false] a#page-back[href='/projects/#{slug}']",
             "Bar Garden"
           )
  end

  @tag spec: "ontic.web.shell.req.phone_rows"
  test "on the phone a list's one add action is an icon in its bar, and its buttons stay on the desk" do
    conn = register_and_log_in_owner(%{conn: build_conn()}).conn

    for {path, bar, desk} <- [
          {~p"/workers", "#start-worker-bar", "#start-worker"},
          {~p"/projects", "#new-project-bar", "#new-project"},
          {~p"/tickets", "#new-ticket-bar", "#new-ticket"}
        ] do
      {:ok, view, _html} = live(conn, path)
      assert has_element?(view, "#page-bar " <> bar)

      assert has_element?(
               view,
               "#page-head [data-page-actions][class*='max-desk:hidden'] " <> desk
             )
    end
  end

  # A child that comes or goes makes the patch take out and put back every child after it.
  @tag spec: "ontic.web.shell.req.phone_tabbar"
  test "a thread and Home have the same neighbours of the rail and in it" do
    conn = register_and_log_in_owner(%{conn: build_conn()}).conn
    s = Ontic.ToolsHelpers.seed!()
    {:ok, thread} = Ontic.Threads.create(s.triage, %{title: "Bar Garden"}, by: :owner)
    {:ok, home, _html} = live(conn, ~p"/")
    {:ok, open, _html} = live(conn, ~p"/chat/#{thread.id}")

    assert has_element?(home, "#tabbar")
    refute has_element?(open, "#tabbar")
    refute has_element?(home, "#rail-pin-open")
    assert has_element?(open, "#rail-pin-open")

    for parent <- [":has(> #shell)", "#rail"] do
      ids = child_ids(home, parent)
      assert length(ids) > 3
      assert child_ids(open, parent) == ids
    end
  end

  defp child_ids(view, parent) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query(parent)
    |> LazyHTML.child_nodes()
    |> LazyHTML.filter("[id]")
    |> LazyHTML.attribute("id")
  end
end
