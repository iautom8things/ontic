defmodule OnticWeb.ThreadsLiveTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Ecto.Query
  import Ontic.RuntimeCase, only: [eventually: 1]
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Repo}
  alias OnticWeb.{Nav, ThreadsLive}

  setup [:register_and_log_in_owner, :rail_by_attention]

  @tag spec: [
         "ontic.web.threads.req.thread_lists",
         "ontic.web.threads.scenario.threads_empty_and_desktop",
         "ontic.web.threads.req.phone_nav",
         "ontic.web.threads.req.discoverable"
       ]
  test "/threads lights phone nav, shows empty state with only chief of staff, and wide redirects to /",
       %{conn: conn} do
    Ontic.Ontology.Seeds.run!()

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Only the chief chats", fn _change ->
        {:ok,
         Repo.update_all(from(a in Agents.Agent, where: a.slug != "chief-of-staff"),
           set: [kind: :system]
         )}
      end)

    {:ok, view, _html} = live(conn, ~p"/threads")
    render_async(view)
    assert has_element?(view, "#tabbar #tab-threads[href='/threads'][aria-current=page]")
    assert Nav.active(ThreadsLive, :index, %{}) == :threads
    assert %{path: "/threads", phone: :tab} = Nav.place(:threads)
    assert page_title(view) =~ "Threads"
    assert has_element?(view, "#threads-empty", "No other threads yet.")
    assert has_element?(view, "#threads-home[href='/']", "Chief of staff")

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
    assert Enum.empty?(LazyHTML.query(html, "#threads-empty"))

    Ontic.ToolsHelpers.session!(s.worker, %{kind: :worker, ticket_ref: "bw-9k1", status: :running})

    Ontic.ToolsHelpers.session!(s.extractor, %{kind: :extractor, status: :running})
    Ontic.ToolsHelpers.session!(s.pm, %{kind: :eval, status: :running})

    {:ok, view, _html} = live(conn, ~p"/threads")
    render_async(view)

    assert %{
             "quiet" => [%{slug: "diagnose"}, %{slug: "triage-pm"}],
             "working" => [%{slug: "bw-9k1"}]
           } = OnticWeb.Live.Shell.threads()

    assert has_element?(view, "#threads #thread-row-triage-pm[href='/chat/triage-pm']")
    assert has_element?(view, "#threads-recent #thread-row-bw-9k1[href='/chat/bw-9k1']")
    refute has_element?(view, "#threads", "Running")
    refute has_element?(view, "#thread-row-worker")
    refute has_element?(view, "#thread-row-backfill-extractor")
    refute has_element?(view, "#threads-empty")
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
    assert has_element?(view, more <> "[aria-expanded=false]", "Show 5 more")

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
