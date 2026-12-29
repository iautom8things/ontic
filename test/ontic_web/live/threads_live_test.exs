defmodule OnticWeb.ThreadsLiveTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Ecto.Query
  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, FleetStub, Repo}
  alias OnticWeb.{Nav, ThreadsLive}

  setup [:register_and_log_in_owner, :rail_by_attention]

  @tag spec: [
         "ontic.web.threads.req.thread_lists",
         "ontic.web.threads.scenario.threads_empty_and_desktop",
         "ontic.web.threads.req.phone_nav",
         "ontic.web.threads.req.discoverable"
       ]
  test "/threads lights phone nav, shows empty state with no chat agent, and wide redirects to /",
       %{conn: conn} do
    Ontic.Ontology.Seeds.run!()

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "No agent chats", fn _change ->
        {:ok, Repo.update_all(Agents.Agent, set: [kind: :system])}
      end)

    {:ok, view, _html} = live(conn, ~p"/threads")
    render_async(view)
    assert has_element?(view, "#tabbar #tab-threads[href='/threads'][aria-current=page]")
    assert Nav.active(ThreadsLive, :index, %{}) == :threads
    assert %{path: "/threads", phone: :tab} = Nav.place(:threads)
    assert page_title(view) =~ "Threads"
    assert has_element?(view, "#threads-empty", "No threads yet.")
    assert has_element?(view, "#threads-home[href='/']", "Home")

    assert {:error, {:live_redirect, %{to: "/"}}} =
             view |> element("#threads") |> render_hook("wide", %{})
  end

  @tag spec: [
         "ontic.web.threads.req.thread_lists",
         "ontic.web.threads.scenario.lists_hide_templates_and_system"
       ]
  test "/threads hides empty state while disconnected and lists chat agents and live workers without templates/system/evals",
       %{conn: conn} do
    s = Ontic.ToolsHelpers.seed!()

    html = conn |> get(~p"/threads") |> html_response(200) |> LazyHTML.from_document()
    refute Enum.empty?(LazyHTML.query(html, "#threads-filter-inbox[aria-checked=true]"))
    refute Enum.empty?(LazyHTML.query(html, "#threads-filter-all[aria-checked=false]"))
    refute Enum.empty?(LazyHTML.query(html, "#threads-home"))
    assert Enum.empty?(LazyHTML.query(html, "#threads-empty"))

    Ontic.ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-9k1", status: :running})

    Ontic.ToolsHelpers.session!(s.extractor, %{kind: :extractor, status: :running})
    Ontic.ToolsHelpers.session!(s.pm, %{kind: :eval, status: :running})

    {:ok, view, _html} = live(conn, ~p"/threads")
    render_async(view)

    assert %{
             "quiet" => [%{slug: "operator"}, %{slug: "triage-pm"}, %{slug: "chief-of-staff"}],
             "working" => [%{slug: "bw-9k1"}]
           } = OnticWeb.Live.Shell.threads()

    assert has_element?(view, "#threads #thread-row-triage-pm[href='/chat/triage-pm']")
    assert has_element?(view, "#threads-recent #thread-row-bw-9k1[href='/chat/bw-9k1']")
    refute has_element?(view, "#threads", "Running")
    refute has_element?(view, "#thread-row-worker")
    refute has_element?(view, "#thread-row-backfill-extractor")
    refute has_element?(view, "#threads-empty")
  end

  @tag spec: ["ontic.web.shell.req.machine_strip", "ontic.web.shell.req.inbox"]
  test "with a linked machine Home arrives with the fold the browser restores", %{conn: conn} do
    FleetStub.use_stub!()
    FleetStub.peer!("annex")

    html = conn |> get(~p"/threads") |> html_response(200) |> LazyHTML.from_document()
    refute Enum.empty?(LazyHTML.query(html, "#threads-filter"))
    assert Enum.empty?(LazyHTML.query(html, "#threads-home"))

    {:ok, view, _} = live(conn, ~p"/threads")
    render_async(view)
    assert has_element?(view, "#threads-machines-fold")
    assert has_element?(view, "#threads-home")
  end

  @tag spec: ["ontic.web.threads.req.thread_lists", "ontic.web.shell.req.inbox"]
  test "a failed read offers Retry and Diagnose instead of an empty list", %{conn: conn} do
    require Phoenix.LiveView
    Ontic.TestEnv.put(:shell_cache_enabled, true)
    {:ok, view, _} = live(conn, ~p"/threads")
    render_async(view)

    :sys.replace_state(view.pid, fn state ->
      socket =
        state.socket
        |> Phoenix.Component.assign(threads: %{}, threads_loading?: true)
        |> Phoenix.LiveView.start_async(:load_threads, fn -> exit(:shutdown) end)

      %{state | socket: socket}
    end)

    render_async(view)
    assert has_element?(view, "#threads-failed [role=alert]", "could not load")
    assert has_element?(view, "#threads-failed-diagnose", "Ask Operator")
    refute has_element?(view, "#threads-empty")
    refute has_element?(view, "#threads-loading")

    view |> element("#threads-filter-all") |> render_click()
    refute has_element?(view, "#threads-empty")
    view |> element("#threads-failed button", "Retry") |> render_click()
    render_async(view)
    refute has_element?(view, "#threads-failed")
    assert has_element?(view, "#threads-filter-all[aria-checked=true]")
    assert has_element?(view, "#threads-quiet #thread-row-triage-pm")
  end

  @tag spec: ["ontic.web.threads.req.thread_lists", "ontic.web.shell.req.inbox"]
  test "after a failed read an update brings the threads and the machines, and the notice leaves",
       %{conn: conn} do
    require Phoenix.LiveView
    FleetStub.use_stub!()
    FleetStub.peer!("annex")
    {:ok, view, _} = live(conn, ~p"/threads")
    render_async(view)
    assert has_element?(view, "#threads-machines", "annex")

    :sys.replace_state(view.pid, fn state ->
      socket =
        state.socket
        |> Phoenix.Component.assign(threads: %{}, peers: [], peer_agents: [])
        |> Phoenix.LiveView.start_async(:load_threads, fn -> exit(:shutdown) end)

      %{state | socket: socket}
    end)

    render_async(view)
    assert has_element?(view, "#threads-failed")
    refute has_element?(view, "#threads-machines", "annex")

    armed = make_ref()
    timer = Process.send_after(self(), :never, to_timeout(minute: 1))

    :sys.replace_state(view.pid, fn state ->
      put_in(state.socket.private[:ontic_threads], {armed, timer})
    end)

    send(view.pid, {:shell_threads, armed})
    render(view)
    refute has_element?(view, "#threads-failed")
    assert has_element?(view, "#threads-quiet #thread-row-triage-pm")
    assert has_element?(view, "#threads-machines", "annex")
  end

  @tag spec: ["ontic.web.threads.req.thread_lists", "ontic.web.shell.req.rail_days"]
  test "the older project managers wait behind Show more, and a tap lists them under their day",
       %{conn: conn} do
    Ontic.ToolsHelpers.seed!()
    [stuck, pinned | off] = pms = repo_pms!(12)

    Ontic.ToolsHelpers.session!(stuck, %{
      status: :ended,
      end_reason: :crashed,
      ended_at: DateTime.utc_now()
    })

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Pin", fn _change ->
        {:ok,
         Repo.update_all(from(p in Ontic.Projects.Project, where: p.lead_agent_id == ^pinned.id),
           set: [rail_pinned: true]
         )}
      end)

    {older, recent} = Enum.split(off, 5)

    folded = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, more?: false}}
    {:noreply, opened} = OnticWeb.ThreadsLive.handle_event("toggle_more", %{}, folded)
    assert opened.assigns.more?

    {:ok, view, _html} = live(conn, ~p"/threads")
    render_async(view)
    view |> element("#threads-filter-all") |> render_click()
    assert has_element?(view, "#threads-needs-you #thread-row-#{stuck.slug}")
    assert has_element?(view, "#threads-quiet #thread-row-#{pinned.slug}")
    assert has_element?(view, "#threads-quiet #thread-row-triage-pm")
    for pm <- recent, do: assert(has_element?(view, "#threads-quiet #thread-row-#{pm.slug}"))
    for pm <- older, do: refute(has_element?(view, "#thread-row-#{pm.slug}"))

    more = "#threads-quiet #threads-more[data-intent=tertiary]"
    assert has_element?(view, more <> "[aria-expanded=false]", "Show 6 more")

    shown = quiet_ids(view)
    view |> element("#threads-more") |> render_click()
    for pm <- pms, do: assert(has_element?(view, "#thread-row-#{pm.slug}"))
    assert has_element?(view, more <> "[aria-expanded=true]", "Show fewer")
    assert has_element?(view, "#threads-quiet #threads-today h2", "Today")

    view |> element("#threads-more") |> render_click()
    assert quiet_ids(view) == shown
  end

  @tag spec: ["ontic.web.shell.req.keep_in_place", "ontic.web.shell.req.preferences"]
  test "More's Keep threads in place switches /threads to fixed mode and keeps day buckets on live refresh",
       %{conn: conn} do
    [older, recent] = repo_pms!(2)
    now = DateTime.utc_now()

    for {agent, days} <- [{older, -3}, {recent, -1}] do
      at = DateTime.add(now, days, :day)
      Ontic.ToolsHelpers.session!(agent, %{status: :ended, inserted_at: at, turn: 0})
      made!(agent, at)
    end

    {:ok, view, _html} = live(conn, ~p"/threads")
    render_async(view)
    assert has_element?(view, "#threads-recent #thread-row-#{recent.slug}")
    refute has_element?(view, "#thread-row-#{older.slug}")
    refute has_element?(view, "#more-rail-mode-toggle")

    view |> element("#tab-more") |> render_click()
    view |> element("#more-rail-mode-toggle[aria-checked=false]") |> render_click()

    assert has_element?(view, "#more-rail-mode-toggle[aria-checked=true]")
    refute has_element?(view, "#threads-quiet")
    assert has_element?(view, "#threads-yesterday #thread-row-#{recent.slug}")
    view |> element("#threads-filter-all") |> render_click()
    assert has_element?(view, "#threads-earlier #thread-row-#{older.slug}[data-presence=off]")

    session =
      Ontic.ToolsHelpers.session!(older, %{status: :running, inserted_at: now, turn: 0})

    :ok = Agents.Presence.announce(session)

    assert eventually(fn ->
             has_element?(
               view,
               "#threads-earlier #thread-row-#{older.slug}[data-presence=working]"
             )
           end)

    assert has_element?(view, "#threads-yesterday #thread-row-#{recent.slug}")
  end

  defp made!(agent, at) do
    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Made earlier", fn _change ->
        {:ok,
         Repo.update_all(from(a in Agents.Agent, where: a.id == ^agent.id),
           set: [inserted_at: at]
         )}
      end)
  end

  defp quiet_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#threads-quiet [id^='thread-row-']")
    |> LazyHTML.attribute("id")
  end

  # Chat agents that lead unpinned repo projects, oldest first.
  defp repo_pms!(n) do
    for _ <- 1..n do
      u = System.unique_integer([:positive])

      {:ok, project} =
        Ontic.Projects.create(:owner, %{name: "Repo #{u}", slug: "repo-#{u}", domain: :work})

      {:ok, %{agent: agent}} =
        Agents.create(:owner, %{
          slug: "repo-#{u}-pm",
          name: "Repo #{u} PM",
          kind: :chat,
          project_id: project.id,
          harness: :claude,
          model: "opus",
          profile: "work",
          permission: :ask
        })

      {:ok, _} =
        Ontic.Ledger.transact({:system, :test}, "Track a repo", fn _change ->
          {:ok,
           Repo.update_all(from(p in Ontic.Projects.Project, where: p.id == ^project.id),
             set: [repo_key: "acme/repo-#{u}", rail_pinned: false, lead_agent_id: agent.id]
           )}
        end)

      agent
    end
  end
end
