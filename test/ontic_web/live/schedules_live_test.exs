defmodule OnticWeb.SchedulesLiveTest do
  # /schedules (ontic.web.shell.req.schedules_page): routines, agent
  # watches, PR watches and maintenance on one page under the focus, a
  # calm empty state with starters, one sheet to make and edit a routine
  # with a live preview, a run history drawer, and Delete with Undo.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, Projects, Repo, Schedules, ToolsHelpers}
  alias Ontic.Schedules.Schedule
  alias OnticWeb.DomainFocus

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

  @tag spec: ["ontic.web.shell.req.row_menus", "ontic.web.shell.req.schedules_page"]
  test "empty state offers starters, and routine row menus open history, keep Delete above Annotate, and handle stale Pause",
       %{conn: conn, pm: pm} do
    {:ok, dead} = OnticWeb.SchedulesLive.mount(%{}, %{}, %Phoenix.LiveView.Socket{})
    assert dead.assigns.page.loading

    empty = open(conn)
    assert has_element?(empty, "#routines-empty", "No routines yet. Start from one of these")
    assert has_element?(empty, "#starter-morning", "Weekdays at 08:30")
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
  test "Set up pre-fills and saves valid schedules while refusing domain-forbidden agents",
       %{conn: conn, pm: pm} do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{name: "Home #{u}", slug: "home-#{u}", domain: :work})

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

    {:ok, _} =
      Ontic.Ledger.transact({:system, :fixture}, "test moves a project", fn _change ->
        {:ok,
         Repo.update_all(from(p in Projects.Project, where: p.id == ^project.id),
           set: [domain: :personal]
         )}
      end)

    view = open(conn)
    view |> element("#starter-setup-morning") |> render_click()
    assert has_element?(view, "#schedule-sheet #schedule_name[value='Weekday morning brief']")
    assert has_element?(view, "#schedule-preview", "Weekdays at 08:30")

    view |> element("#schedule-agent-#{lead.slug}") |> render_click()
    assert has_element?(view, "#schedule-refusal", "Work profiles never run personal projects.")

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
    view |> form("#schedule-form", schedule: %{time: "09:15"}) |> render_change()
    assert has_element?(view, "#schedule-preview", "Daily at 09:15")

    view |> form("#schedule-form") |> render_submit()
    render_async(view)
    refute has_element?(view, "#schedule-sheet")

    assert [%Schedule{id: id, cron: "15 9 * * *", agent_id: agent_id, delivery: :own_thread}] =
             Schedules.list()

    assert agent_id == pm.id
    assert has_element?(view, "#routine-#{id}", "Daily at 09:15")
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

  @tag spec: ["ontic.web.shell.req.schedules_page", "ontic.schedules.req.stop_watches"]
  test "agent and PR watches list under the focus and stop from the page", %{conn: conn, pm: pm} do
    now = DateTime.utc_now()

    watch =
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

    pr =
      Repo.insert!(%Ontic.PrWatcher.Watch{
        repo_slug: "northwind/cedar",
        pr_number: 123,
        domain: :work,
        target_kind: :agent,
        target_ref: pm.id,
        checks_state: :failure,
        review_state: :changes_requested,
        last_checked_at: now,
        expires_at: DateTime.add(now, 86_400)
      })

    personal = routine!(pm, %{"name" => "Work only"})
    view = open(conn)

    assert has_element?(view, "#watch-#{watch.id}", "PR 2141 checks")
    assert has_element?(view, "#watch-#{watch.id}", "Until the PR merged.")
    assert has_element?(view, "#pr-watch-#{pr.id}", "northwind/cedar #123")
    assert has_element?(view, "#pr-watch-#{pr.id} [data-lamp=stuck]", "Checks failing")
    assert has_element?(view, "#pr-watch-#{pr.id}", "Changes requested.")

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
             "held for the daily budget. Checks again #{Ontic.Stamp.at(retry_at)}"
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
