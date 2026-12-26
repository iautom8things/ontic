defmodule OnticWeb.StandaloneThreadsLiveTest do
  # Stage UX1: New thread in one tap from the rail, /threads and Cmd K, the
  # Project picker in Session info, Edit agent beside the name it edits, and
  # the rail's Settings footer.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{FakeHarness, Runtime, Threads}

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    seeded = Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    %{s: seeded}
  end

  defp page(conn, path) do
    {:ok, view, _html} = live(conn, path)

    assert eventually(
             fn -> :sys.get_state(view.pid).socket.assigns[:loading_history] == nil end,
             5_000
           )

    view
  end

  defp texts(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&LazyHTML.text/1)
  end

  @tag spec: [
         "ontic.web.threads.req.new_thread",
         "ontic.web.threads.req.blank_thread",
         "ontic.web.shell.req.rail"
       ]
  test "New thread opens from rail, /threads, and Cmd K, and the first message names and lists it",
       %{conn: conn} do
    {:ok, threads, _html} = live(conn, ~p"/threads")
    render_async(threads)

    assert has_element?(
             threads,
             "#rail-head #rail-new-thread[data-intent=secondary][aria-label='New thread']",
             "New"
           )

    assert has_element?(
             threads,
             "#rail nav.mask-t-from-transparent.mask-t-to-6.pb-6 #nav-home [data-mark-slot] [data-mark].size-\\(--o-av-32\\)"
           )

    assert has_element?(
             threads,
             "#threads-home [data-mark-slot] [data-mark].size-\\(--o-av-40\\)"
           )

    {:error, {:live_redirect, %{to: "/chat/" <> from_list}}} =
      threads |> element("#threads-new-thread") |> render_click()

    {:ok, agents, _html} = live(conn, ~p"/agents")

    {:error, {:live_redirect, %{to: "/chat/" <> from_palette}}} =
      agents |> element("#palette-actions button", "New thread") |> render_click()

    plain = Ontic.Agents.get("plain")

    for id <- [from_list, from_palette] do
      assert %{project_id: nil, agent_id: agent_id} = Threads.get(id)
      assert agent_id == plain.id
    end

    view = page(conn, "/chat/" <> from_list)
    assert has_element?(view, "#thread-title", "New thread")
    assert has_element?(view, "#thread-focus-#{from_list}[phx-mounted*='composer-input']")
    refute has_element?(view, "#thread-row-#{from_list}")
    assert has_element?(view, "#rail-new-thread[aria-current=page][data-state=current]")
    assert texts(view, "#rail [aria-current=page]") |> length() == 1

    # Inside a thread New thread patches on the one socket.
    view |> element("#rail-new-thread") |> render_click()
    "/chat/" <> patched = assert_patch(view)
    assert %{project_id: nil} = Threads.get(patched)

    view
    |> element("#composer")
    |> render_hook("send", %{"text" => "Plan the poller move", "message_id" => "first"})

    assert eventually(fn -> Runtime.lookup({:thread, patched}) != nil end, 5_000)
    assert Threads.get(patched).title == "Plan the poller move"
    assert has_element?(view, "#thread-title", "Plan the poller move")
    refute has_element?(view, "#thread-focus-#{patched}")

    row = "#rail #thread-row-#{patched}[aria-current=page]"
    assert eventually(fn -> has_element?(view, row, "Plan the poller move") end, 2_000)
    refute has_element?(view, "#rail-new-thread[aria-current]")
  end

  @tag spec: [
         "ontic.web.threads.req.project_picker",
         "ontic.web.threads.req.edit_agent_inline"
       ]
  test "Session info files standalone threads under a project, and Edit agent sits beside the agent name",
       %{conn: conn, s: s} do
    {:ok, thread} = Threads.create_standalone(%{}, by: :owner)
    view = page(conn, "/chat/" <> thread.id)
    refute has_element?(view, "#thread-project")

    view |> element("#thread-info") |> render_click()
    assert has_element?(view, "#session-info #session-info-project-none[aria-checked=true]")

    view |> element("#session-info-project-#{s.triage.id}") |> render_click()
    assert Threads.get(thread.id).project_id == s.triage.id
    assert has_element?(view, "#thread-project[href='/projects/triage']", s.triage.name)

    view |> element("#session-info-project-none") |> render_click()
    assert Threads.get(thread.id).project_id == nil
    refute has_element?(view, "#thread-project")

    {:ok, project_thread} = Threads.create(s.triage, %{}, by: :owner)
    filed = page(conn, "/chat/" <> project_thread.id)
    filed |> element("#thread-info") |> render_click()
    assert has_element?(filed, "#session-info-project-#{s.triage.id}[aria-checked=true]")

    assert has_element?(filed, "#thread-agent + #thread-definition[href='/agents/triage-pm']")
    assert has_element?(filed, "#thread-title + #thread-rename .hero-pencil-mini")
    assert has_element?(filed, "#thread-definition .hero-adjustments-horizontal-mini")
    refute has_element?(filed, "[class~='max-desk:hidden'] #thread-definition")

    chat = page(conn, ~p"/chat/triage-pm")

    assert has_element?(
             chat,
             "#thread-title-line #thread-title + #thread-definition[href='/agents/triage-pm'][aria-label='Edit agent']"
           )

    refute has_element?(chat, "#thread-rename")

    for v <- [chat, filed] do
      labels = texts(v, "#thread-header a, #thread-header button")
      assert Enum.reject(labels, &(&1 =~ ~r/\bEdit\b/)) == labels
    end
  end

  @tag spec: [
         "ontic.web.threads.req.composer_quota",
         "ontic.web.shell.req.settings_footer",
         "ontic.web.shell.req.preferences"
       ]
  test "toolbar rings open Usage for a profile, and the Settings gear opens device preferences",
       %{conn: conn} do
    use_usage_fixture()

    {:ok, thread} =
      Threads.create_standalone(%{harness: :claude, profile: "personal"}, by: :owner)

    view = page(conn, "/chat/#{thread.id}")
    render_async(view)

    view |> element("#toolbar-rings button[title*='work']") |> render_click()
    assert has_element?(view, "#thread-inspector section[aria-current=true]", "work")
    assert has_element?(view, "#thread-inspector #usage-reveal[data-reveal^=profile-]")
    assert has_element?(view, "#usage-domain-all[aria-checked=true]")

    {:ok, look, _html} = live(conn, ~p"/look")

    assert has_element?(
             look,
             "#rail-toolbar #rail-settings[aria-expanded=false][aria-current=page][data-state=current]"
           )

    for path <- ~w(/look /domains /instances /sessions),
        do: refute(has_element?(look, "#rail-places a[href='#{path}']"))

    look |> element("#rail-settings") |> render_click()

    sheet =
      "#rail-settings-sheet[data-anchor='#rail-settings'][data-follow][data-top-boundary='#rail-head']"

    assert has_element?(look, sheet <> " #theme-segment")
    assert has_element?(look, sheet <> " #night-look-ontic[aria-checked=true]")
    assert has_element?(look, sheet <> " #activity-segment")
    assert has_element?(look, sheet <> " #rail-mode-toggle[aria-checked=false]")
    assert has_element?(look, sheet <> " #alerts-switch[role=switch][data-alerts-on]")

    links =
      look
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#rail-settings-sheet a")
      |> LazyHTML.attribute("href")

    assert links == ["/settings"]

    look |> element("#rail-settings") |> render_click()
    refute has_element?(look, "#rail-settings-sheet")
    assert OnticWeb.NewThread.machines(%{"local" => "true"}) == []
  end
end
