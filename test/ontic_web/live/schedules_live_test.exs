defmodule OnticWeb.SchedulesLiveTest do
  # /schedules (ontic.web.shell.req.schedules_page): routines, agent
  # watches, PR watches and maintenance on one page under the focus, a
  # calm empty state with starters, one sheet to make and edit a routine
  # with a live preview, a run history drawer, and Delete with Undo.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Projects, Repo, Schedules, ToolsHelpers}
  alias Ontic.Schedules.Schedule
  alias OnticWeb.{DomainFocus, SchedulesLive}

  setup :register_and_log_in_owner

  setup do
    Ontic.TestEnv.put(Ontic.Watches, ready: true)
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
  end

  defp routine!(agent, extra \\ %{}) do
    {:ok, schedule} =
      Schedules.create(
        Map.merge(
          %{
            "name" => "Morning brief",
            "prompt" => "Summarize what changed overnight.",
            "agent_id" => agent.id,
            "cron" => "30 8 * * 1-5",
            "delivery" => "main_chat"
          },
          extra
        )
      )

    schedule
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/schedules")
    render_async(view)
    view
  end

  @tag spec: "ontic.web.shell.req.schedules_page"
  test "a reader in another zone reads which zone each clock is in", %{conn: conn, pm: pm} do
    routine!(pm)
    refute has_element?(open(conn), "#schedules-zones")

    host = Ontic.Ops.LocalZone.name()

    # The same clock under another name.
    if other = %{"Etc/UTC" => "UTC", "America/New_York" => "US/Eastern"}[host] do
      view = conn |> put_connect_params(%{"browser_zone" => other}) |> open()
      refute has_element?(view, "#schedules-zones")
    end

    reader = if host == "Asia/Tokyo", do: "Europe/Paris", else: "Asia/Tokyo"
    view = conn |> put_connect_params(%{"browser_zone" => reader}) |> open()

    assert has_element?(
             view,
             "#schedules-zones",
             "Schedules run on #{host} time. Next runs are shown in #{reader} time."
           )
  end

  @tag spec: "ontic.web.shell.req.schedules_page"
  test "filters keep the last rows until the answer, and a miss offers only Clear filters",
       %{conn: conn, pm: pm} do
    schedule = routine!(pm)
    view = open(conn)
    row = "routine-" <> schedule.id
    render_hook(view, "ctx_open", %{"row" => row})

    # Hold the sandbox connection while the next read waits for it.
    Repo.checkout(fn ->
      view |> element("#schedules-filters") |> render_change(%{"state" => "attention"})
      assert has_element?(view, "#schedules-menus.opacity-50[aria-busy=true][inert] ##{row}")
      refute has_element?(view, "#schedules-ctx-menu")
      assert has_element?(view, "#schedules-filters-clear")
    end)

    render_async(view)
    refute has_element?(view, "#schedules-menus[inert]")
    refute has_element?(view, "##{row}")
    assert has_element?(view, "#schedules-page [data-empty]", "No schedules match these filters")
    refute has_element?(view, "#starter-morning")
    assert has_element?(view, "#maintenance")

    view |> element("#schedules-filters-clear") |> render_click()
    render_async(view)
    assert has_element?(view, "##{row}")
    refute has_element?(view, "#schedules-page [data-empty]")
  end

  @tag spec: "ontic.web.shell.req.schedules_page"
  test "a failed refresh keeps rows and filters until Retry succeeds", %{conn: conn, pm: pm} do
    require Phoenix.LiveView
    schedule = routine!(pm)
    view = open(conn)
    view |> element("#schedules-filters") |> render_change(%{"state" => "active"})
    render_async(view)

    :sys.replace_state(view.pid, fn state ->
      socket =
        Phoenix.LiveView.start_async(state.socket, :load_schedules, fn -> exit(:shutdown) end)

      %{state | socket: socket}
    end)

    render_async(view)
    assert has_element?(view, "#routine-#{schedule.id}")
    assert has_element?(view, "#schedules-failed-diagnose")
    assert has_element?(view, "#schedules-filters-clear")
    view |> element("#schedules-failed button", "Retry") |> render_click()
    render_async(view)
    refute has_element?(view, "#schedules-failed")
    assert has_element?(view, "#schedules-filters-state-chip", "Active")
  end

  @tag spec: "ontic.web.shell.req.schedules_page"
  test "changing focus discards the page and row lookups even if the read fails",
       %{conn: conn, pm: pm} do
    schedule = routine!(pm)
    view = open(conn)
    params = %{"row" => "routine-" <> schedule.id}
    render_hook(view, "ctx_open", params)
    socket = :sys.get_state(view.pid).socket
    assert socket.assigns.ctx
    socket = %{socket | transport_pid: nil}
    {:noreply, socket} = SchedulesLive.handle_info({:domain_focus_changed, :personal}, socket)
    refute socket.assigns.ctx
    refute socket.assigns.page.result

    assert %{routines: [], watches: [], prs: [], maintenance: []} =
             socket.private.schedules_ctx_data

    {:noreply, socket} = SchedulesLive.handle_async(:load_schedules, {:exit, :shutdown}, socket)
    {:noreply, socket} = SchedulesLive.handle_event("ctx_open", params, socket)
    refute socket.assigns.ctx
    refute socket.assigns.page.ok?
  end

  @tag spec: ["ontic.web.shell.req.row_menus", "ontic.web.shell.req.schedules_page"]
  test "empty state offers starters, and routine row menus open history, keep Delete above Annotate, and handle stale Pause",
       %{conn: conn, pm: pm} do
    {:ok, dead} = OnticWeb.SchedulesLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
    assert dead.assigns.page.loading

    empty = open(conn)
    assert has_element?(empty, "#routines-empty", "No routines yet. Start from one of these")
    assert has_element?(empty, "#starter-morning", "Weekdays at 8:30\u00A0AM")
    assert has_element?(empty, "#agent-watches-empty", "No agent is watching anything.")

    schedule = routine!(pm)
    view = open(conn)

    refute has_element?(view, "#schedules-ctx-menu")
    render_hook(view, "ctx_open", %{"row" => "routine-" <> schedule.id, "x" => 400, "y" => 220})
    assert has_element?(view, "#schedules-ctx-menu[role=menu]")

    assert has_element?(
             view,
             "#schedules-ctx-menu [role=separator] + [role=menuitem]",
             "Delete schedule"
           )

    assert has_element?(view, "#schedules-ctx-annotate", "Annotate page")

    view |> element("#schedules-ctx-menu [role=menuitem]", "Run history") |> render_click()
    assert has_element?(view, "#schedule-history-sheet")
    refute has_element?(view, "#schedules-ctx-menu")

    render_hook(view, "ctx_open", %{"row" => "routine-" <> schedule.id})
    assert {:ok, %{enabled: false}} = Schedules.set_enabled(schedule, false)
    view |> element("#schedules-ctx-menu [role=menuitem]", "Pause schedule") |> render_click()
    assert %{enabled: false, next_run_at: nil} = Schedules.get(schedule.id)
  end

  @tag spec: "ontic.web.shell.req.schedules_page"
  test "Set up pre-fills and saves valid schedules and any agent can be picked",
       %{conn: conn, pm: pm} do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Home #{u}", slug: "home-#{u}", domain: :personal})

    v = Agents.current_version(pm)

    {:ok, %{agent: lead}} =
      Agents.create(:owner, %{
        slug: "home-pm-#{u}",
        name: "Home PM",
        kind: :chat,
        project_id: project.id,
        harness: v.harness,
        model: v.model,
        profile: v.profile,
        permission: v.permission,
        tools: v.tools
      })

    view = open(conn)
    view |> element("#starter-setup-morning") |> render_click()
    assert has_element?(view, "#schedule-sheet #schedule_name[value='Weekday morning brief']")
    assert has_element?(view, "#schedule-preview", "Weekdays at 8:30\u00A0AM")

    view |> element("#schedule-agent-#{lead.slug}") |> render_click()
    refute has_element?(view, "#schedule-refusal")

    view |> element("#schedule-agent-triage-pm") |> render_click()
    assert has_element?(view, "#schedule-agent-triage-pm[aria-checked=true]")

    view |> element("#schedule-cadence-custom") |> render_click()
    view |> form("#schedule-form", schedule: %{cron: "0 0 30 2 *"}) |> render_change()
    assert has_element?(view, "#schedule-cron-error", "That schedule never comes")

    # Often is allowed, and its price is said.
    view |> form("#schedule-form", schedule: %{cron: "* * * * *"}) |> render_change()
    refute has_element?(view, "#schedule-cron-error")
    assert has_element?(view, "#schedule-cost", "This is up to 1440 a day")

    view |> element("#schedule-cadence-daily") |> render_click()
    refute has_element?(view, "#schedule-cost")
    # The field's own script writes the hidden time.
    view |> element("#schedule-form") |> render_change(%{schedule: %{time: "09:15"}})
    assert has_element?(view, "#schedule-preview", "Daily at 9:15\u00A0AM")

    view |> form("#schedule-form") |> render_submit()
    render_async(view)
    refute has_element?(view, "#schedule-sheet")

    assert [%Schedule{id: id, cron: "15 9 * * *", agent_id: agent_id, delivery: :own_thread}] =
             Schedules.list()

    assert agent_id == pm.id
    assert has_element?(view, "#routine-#{id}", "Daily at 9:15\u00A0AM")
    assert has_element?(view, "#routine-#{id}", "Triage PM, in its own thread")
  end

  @tag spec: "ontic.web.shell.req.schedules_page"
  test "a prompt that looks like it holds a secret says so and saves when they say so",
       %{conn: conn, pm: pm} do
    ToolsHelpers.use_secrets(impl: Ontic.FoundSecrets)
    view = open(conn)
    view |> element("#schedule-new") |> render_click()
    view |> element("#schedule-agent-#{pm.slug}") |> render_click()

    view
    |> form("#schedule-form", schedule: %{name: "Fetch", prompt: "Use ghp_abc"})
    |> render_submit()

    assert has_element?(view, "#schedule-secret", "This prompt looks like it holds a secret.")
    assert Schedules.list() == []

    view |> element("#schedule-save-anyway") |> render_click()
    refute has_element?(view, "#schedule-sheet")
    assert [%Schedule{name: "Fetch", prompt: "Use ghp_abc"}] = Schedules.list()
  end

  @tag spec: "ontic.web.shell.req.schedules_page"
  test "a routine pauses in place, runs now, opens its history, and Delete leaves Undo",
       %{conn: conn, pm: pm} do
    ToolsHelpers.session!(pm)
    schedule = routine!(pm)
    view = open(conn)
    row = "#routine-#{schedule.id}"

    view |> element("#routine-switch-#{schedule.id}") |> render_click()
    render_async(view)
    assert has_element?(view, "#routine-switch-#{schedule.id}[aria-checked=false]")
    assert has_element?(view, "#routine-next-#{schedule.id}", "Paused")
    refute has_element?(view, "#{row}.opacity-50")

    view |> element("#routine-run-#{schedule.id}") |> render_click()
    assert %{success: 1} = Oban.drain_queue(queue: :watches)
    render_async(view)
    assert has_element?(view, "#routine-last-#{schedule.id} [data-lamp=done]", "Sent")

    view |> element("#routine-history-#{schedule.id}") |> render_click()
    assert has_element?(view, "#schedule-history-sheet #schedule-history-runs li", "Run now")
    view |> element("#schedule-history-close") |> render_click()
    refute has_element?(view, "#schedule-history-sheet")

    refute has_element?(view, "#{row} #schedule-delete")
    view |> element("#routine-edit-#{schedule.id}") |> render_click()
    view |> element("#schedule-delete") |> render_click()
    render_async(view)
    refute has_element?(view, row)
    assert has_element?(view, "#schedule-undo-toast", "Deleted Morning brief.")

    view |> element("#schedule-undo-toast button", "Undo") |> render_click()
    render_async(view)
    assert has_element?(view, row)
    refute has_element?(view, "#schedule-undo-toast")
  end

  defp watch!(pm, now) do
    Repo.insert!(%Ontic.Watches.Watch{
      domain: :work,
      kind: :interval,
      target_type: :agent,
      target_id: pm.id,
      max_runs: 10,
      interval_seconds: 300,
      expires_at: DateTime.add(now, 3600),
      next_run_at: DateTime.add(now, 300),
      label: "PR 2141 checks",
      stop_condition: "the PR merged"
    })
  end

  defp pr_watch!(pm, now, number) do
    Repo.insert!(%Ontic.PrWatcher.Watch{
      repo_slug: "northwind/cedar",
      pr_number: number,
      domain: :work,
      target_kind: :agent,
      target_ref: pm.id,
      checks_state: :failure,
      review_state: :changes_requested,
      last_checked_at: now,
      expires_at: DateTime.add(now, 86_400)
    })
  end

  @tag spec: "ontic.web.shell.req.schedules_page"
  test "a PR watch keeps filters available without hiding routine starters", %{conn: conn, pm: pm} do
    pr = pr_watch!(pm, DateTime.utc_now(), 123)
    view = open(conn)

    assert has_element?(view, "#pr-watch-#{pr.id}")
    assert has_element?(view, "#schedules-filters")
    assert has_element?(view, "#starter-morning")
    assert has_element?(view, "#starter-digest")
    assert has_element?(view, "#starter-sweep")

    Repo.checkout(fn ->
      view |> element("#schedules-filters") |> render_change(%{"state" => "attention"})
      assert has_element?(view, "#schedules-menus[inert] #starter-morning")
    end)

    render_async(view)
    refute has_element?(view, "#starter-morning")
    assert has_element?(view, "#routines-empty", "No routines match these filters")
  end

  @tag spec: "ontic.web.shell.req.schedules_page"
  test "the two watch lists page independently and filters reset both", %{conn: conn, pm: pm} do
    now = DateTime.utc_now()
    for _ <- 1..26, do: watch!(pm, now)
    for number <- 1..16, do: pr_watch!(pm, now, number)
    view = open(conn)

    assert has_element?(view, "#agent-watches-title", "26")
    assert has_element?(view, "#pr-watches-title", "16")
    view |> element("#watches-next") |> render_click()
    render_async(view)
    assert has_element?(view, "#watches-position", "Page 2 of 2")
    assert has_element?(view, "#pr-watches-position", "Page 1 of 2")

    view |> element("#pr-watches-next") |> render_click()
    render_async(view)
    assert has_element?(view, "#watches-position", "Page 2 of 2")
    assert has_element?(view, "#pr-watches-position", "Page 2 of 2")

    view |> element("#schedules-filters") |> render_change(%{"state" => "active"})
    render_async(view)
    assert has_element?(view, "#watches-position", "Page 1 of 2")
    assert has_element?(view, "#pr-watches-position", "Page 1 of 2")
    refute has_element?(view, "#starter-morning")
  end

  defp project!(name, slug, domain) do
    {:ok, project} = Projects.create(:owner, %{name: name, slug: slug, domain: domain})
    {:ok, _pm} = Projects.Lead.ensure(:owner, project)
    Projects.get(project.id, as: :owner)
  end

  defp pick(view, filters) do
    view |> element("#schedules-filters") |> render_change(filters)
    render_async(view)
  end

  defp made!(row, days) do
    at = DateTime.add(DateTime.utc_now(), -days, :day)
    row |> Ecto.Changeset.change(inserted_at: at) |> Repo.update!()
  end

  @tag spec: "ontic.web.shell.req.schedules_page"
  test "each row names its project and its age, and the filters narrow all three lists",
       %{conn: conn, pm: pm} do
    now = DateTime.utc_now()
    garden = project!("Garden", "garden", :work)
    larkspur = project!("Larkspur", "larkspur", :personal)
    lead = Agents.get(garden.lead_agent_id)

    ours = lead |> routine!(%{"name" => "Water the beds"}) |> made!(20)
    theirs = routine!(Agents.get(larkspur.lead_agent_id), %{"name" => "Order seeds"})
    none = routine!(Agents.get("chief-of-staff"), %{"name" => "Morning round"})
    watch = lead |> watch!(now) |> made!(1)
    pr = lead |> pr_watch!(now, 7) |> made!(3)
    for number <- 100..115, do: pr_watch!(pm, now, number)

    view = open(conn)
    assert has_element?(view, "#routine-#{ours.id} [data-origin]", "Garden")
    assert has_element?(view, "#routine-#{ours.id} [data-origin]", "20 days ago")
    assert has_element?(view, "#routine-#{none.id} [data-origin]", "No project")
    assert has_element?(view, "#watch-#{watch.id} [data-origin]", "1 day ago")
    assert has_element?(view, "#watch-#{watch.id} [data-domain=work]")

    # The PR of the project stands on the second page until the filter narrows the list.
    refute has_element?(view, "#pr-watch-#{pr.id}")
    view |> element("#pr-watches-next") |> render_click()
    render_async(view)
    assert has_element?(view, "#pr-watch-#{pr.id} [data-origin]", "3 days ago")

    assert has_element?(view, "#schedules-filters-project", "Garden")
    assert has_element?(view, "#schedules-filters-project", "Larkspur")

    ours |> Ecto.Changeset.change(runs_count: 12) |> Repo.update!()
    pr |> Ecto.Changeset.change(checks_count: 1, checks_since: now) |> Repo.update!()

    pick(view, %{"project" => "garden"})
    assert has_element?(view, "#routine-#{ours.id} [data-times]", "Ran 12 times")
    since = "Checked once since #{Ontic.Stamp.date(Ontic.Stamp.local_date(now), now)}"
    assert has_element?(view, "#pr-watch-#{pr.id} [data-times]", since)

    for id <- ["routine-#{ours.id}", "watch-#{watch.id}", "pr-watch-#{pr.id}"],
        do: assert(has_element?(view, "#" <> id))

    for hidden <- [theirs, none], do: refute(has_element?(view, "#routine-#{hidden.id}"))
    assert has_element?(view, "#pr-watches-title", "1")

    # A row that left does not open its menu or act.
    render_hook(view, "ctx_open", %{"row" => "routine-#{theirs.id}"})
    refute has_element?(view, "#schedules-ctx-menu")

    pick(view, %{"project" => "garden", "agent" => pm.id})
    assert has_element?(view, "#schedules-empty")

    pick(view, %{"project" => ":none", "agent" => ""})
    assert has_element?(view, "#routine-#{none.id}")
    refute has_element?(view, "#routine-#{ours.id}")

    pick(view, %{"project" => "", "domain" => "personal"})
    assert has_element?(view, "#routine-#{theirs.id}")
    # No domain, so it shows under each, as under every focus.
    assert has_element?(view, "#routine-#{none.id}")
    refute has_element?(view, "#routine-#{ours.id}")
    refute has_element?(view, "#watch-#{watch.id}")
    refute has_element?(view, "#schedules-filters-project", "Garden")

    # The focus is the domain then, so the filter leaves and hides nothing more.
    DomainFocus.set(:work)
    render_async(view)
    refute has_element?(view, "#schedules-filters-domain")
    assert has_element?(view, "#routine-#{ours.id}")
    refute has_element?(view, "#routine-#{theirs.id}")
  end

  @tag spec: ["ontic.web.shell.req.schedules_page", "ontic.schedules.req.stop_watches"]
  test "agent and PR watches list under the focus and stop from the page", %{conn: conn, pm: pm} do
    now = DateTime.utc_now()

    watch = watch!(pm, now)
    pr = pr_watch!(pm, now, 123)
    personal = routine!(pm, %{"name" => "Work only"})
    view = open(conn)

    assert has_element?(view, "#watch-#{watch.id}", "PR 2141 checks")
    assert has_element?(view, "#watch-#{watch.id}", "Until the PR merged.")
    assert has_element?(view, "#pr-watch-#{pr.id}", "northwind/cedar #123")
    assert has_element?(view, "#pr-watch-#{pr.id} [data-lamp=stuck]", "Checks failing")
    assert has_element?(view, "#pr-watch-#{pr.id}", "Changes requested.")
    assert has_element?(view, "#open-prs[href='/prs']")
    refute has_element?(view, "#pr-watches-all")
    view |> element("#schedules-filters") |> render_change(%{"state" => "attention"})
    render_async(view)
    assert has_element?(view, "#routines-empty", "No routines match these filters")
    assert has_element?(view, "#agent-watches-empty", "No agent watches match these filters")
    assert has_element?(view, "#pr-watch-#{pr.id}")
    refute has_element?(view, "#starter-morning")
    view |> element("#schedules-filters-clear") |> render_click()
    render_async(view)

    watch |> Ecto.Changeset.change(status: :paused, runs_count: 7) |> Repo.update!()
    Ontic.Watches.broadcast({:agent, pm.id})
    render_async(view)
    assert has_element?(view, "#watch-#{watch.id}", "Paused after a quiet week. 7 of 10 runs")
    view |> element("#watch-keep-#{watch.id}") |> render_click()
    render_async(view)
    assert Repo.reload!(watch).status == :active
    refute has_element?(view, "#watch-keep-#{watch.id}")

    Repo.reload!(watch)
    |> Ecto.Changeset.change(
      held: :budget,
      backoff: :x1_5,
      max_interval_seconds: 600,
      quiet_streak: 3
    )
    |> Repo.update!()

    Ontic.Watches.broadcast({:agent, pm.id})
    render_async(view)
    retry_at = Repo.reload!(watch).next_run_at

    assert has_element?(
             view,
             "#watch-#{watch.id}",
             "held by your daily limit. Checks again #{Ontic.Stamp.at(retry_at)}"
           )

    assert has_element?(view, "#watch-#{watch.id}", "Slowed to every 10 min")
    Repo.reload!(watch) |> Ecto.Changeset.change(status: :paused) |> Repo.update!()
    Ontic.Watches.broadcast({:agent, pm.id})
    send(view.pid, :flush_schedules_refresh)
    render_async(view)
    assert has_element?(view, "#watch-keep-#{watch.id}")
    view |> element("#watch-stop-#{watch.id}") |> render_click()
    render_async(view)
    refute has_element?(view, "#watch-#{watch.id}")
    assert Repo.reload!(watch).status == :cancelled

    view |> element("#pr-watch-stop-#{pr.id}") |> render_click()
    render_async(view)
    refute has_element?(view, "#pr-watch-#{pr.id}")
    assert Repo.reload!(pr).status == :stopped

    DomainFocus.set(:personal)
    render_async(view)
    refute has_element?(view, "#routine-#{personal.id}")
  end
end
