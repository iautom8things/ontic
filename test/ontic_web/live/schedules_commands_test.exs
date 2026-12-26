defmodule OnticWeb.SchedulesCommandsTest do
  # Command routines on /schedules (ontic.command_routines.req.page): a row says how
  # the last run went, who hears it and what comes next, follows a run that goes on,
  # and starts, stops, pauses and deletes it in place.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: ["ontic.command_routines.req.page", "ontic.web.shell.req.schedules_page"]

  import Phoenix.LiveViewTest

  alias Ontic.{CommandRoutines, Repo, Schedules, ToolsHelpers}
  alias Ontic.CommandRoutines.Run
  alias OnticWeb.DomainFocus

  setup :register_and_log_in_owner

  setup do
    Ontic.TestEnv.put(Ontic.Watches, ready: true)
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
  end

  defp command!(attrs \\ %{}, columns \\ %{}) do
    {:ok, routine} =
      CommandRoutines.create(
        Map.merge(
          %{
            "name" => "Nightly tests",
            "script" => "make test",
            "cron" => "47 4 * * *",
            "domain" => "work"
          },
          attrs
        )
      )

    change!(routine, columns)
  end

  defp run!(routine, attrs) do
    now = DateTime.utc_now()

    Repo.insert!(
      struct!(
        Run,
        Map.merge(
          %{
            routine_id: routine.id,
            trigger: "scheduled",
            name: routine.name,
            script: routine.script,
            folder: routine.folder,
            time_limit_minutes: 240,
            started_at: DateTime.add(now, -60)
          },
          attrs
        )
      )
    )
  end

  defp ended!(routine, outcome, attrs \\ %{}),
    do: run!(routine, Map.merge(%{outcome: outcome, finished_at: DateTime.utc_now()}, attrs))

  defp change!(row, columns), do: row |> Ecto.Changeset.change(columns) |> Repo.update!()

  # A run's Keeper writes the row and says so. No Keeper lives in a test.
  defp becomes!(view, run, columns) do
    run |> Repo.reload!() |> change!(columns)
    CommandRoutines.broadcast(run.routine_id, run.id)
    refreshed(view)
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/schedules")
    render_async(view)
    view
  end

  # A second change within 150 ms waits for a timer. This asks for it now.
  defp refreshed(view) do
    send(view.pid, :flush_schedules_refresh)
    render_async(view)
  end

  defp rows(view) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query("#routines-list > li")
    |> LazyHTML.attribute("id")
  end

  defp menu(view, routine) do
    render_hook(view, "ctx_open", %{"row" => "command-" <> routine.id})
    view |> element("#schedules-ctx-menu") |> render()
  end

  defp pick(view, label),
    do: view |> element("#schedules-ctx-menu [role=menuitem]", label) |> render_click()

  test "a row says how the last run went, who hears it and what comes next, the failing one first",
       %{conn: conn, pm: pm} do
    {:ok, prompt} =
      Schedules.create(%{
        "name" => "Morning brief",
        "prompt" => "Summarize the night.",
        "agent_id" => pm.id,
        "cron" => "30 8 * * 1-5",
        "delivery" => "main_chat"
      })

    fresh = command!(%{"name" => "Check certificates", "domain" => "personal"})

    paused = command!(%{"name" => "Vacuum the archive"})
    {:ok, _} = CommandRoutines.set_enabled(paused, false, by: pm.slug, note: "the disk is full")

    by_hand = command!(%{"name" => "Restore staging", "cron" => nil})
    ended!(by_hand, "stopped", %{stopped_by: "owner", reason: "Stopped by the owner."})

    failing = command!(%{"agent_id" => pm.id}, %{failing_since: DateTime.utc_now()})
    ended!(failing, "ok")

    run =
      ended!(failing, "failed", %{
        exit_code: 2,
        reason: "Exit code 2.",
        last_line: "3 suites failed"
      })

    view = open(conn)

    assert rows(view) ==
             ["command-#{failing.id}", "routine-#{prompt.id}"] ++
               Enum.map([fresh, paused, by_hand], &"command-#{&1.id}")

    row = "#command-#{failing.id}"
    assert has_element?(view, "#{row} a[href='/schedules/commands/#{failing.id}']", failing.name)
    assert has_element?(view, row, "Daily at 04:47")
    assert has_element?(view, row, "Tells Triage PM")
    assert has_element?(view, "#command-state-#{failing.id} [data-lamp=stuck]", "Failed")
    assert has_element?(view, "#command-state-#{failing.id}", "3 suites failed")
    assert has_element?(view, "#command-diagnose-#{failing.id}")
    assert has_element?(view, "#command-strip-#{failing.id} a[href$='?run=#{run.id}']")
    assert has_element?(view, "#command-switch-#{failing.id}[aria-checked=true]")

    assert has_element?(view, "#command-state-#{fresh.id}", "Not run yet")
    assert has_element?(view, "#command-#{fresh.id}", "Tells you on Home")
    assert has_element?(view, "#command-next-#{fresh.id}", "Next")

    assert has_element?(view, "#command-switch-#{paused.id}[aria-checked=false]")

    assert has_element?(
             view,
             "#command-next-#{paused.id}",
             "Paused by Triage PM: the disk is full"
           )

    assert has_element?(view, "#command-#{by_hand.id}", "Only when started")
    assert has_element?(view, "#command-state-#{by_hand.id}", "Stopped by you")
    refute has_element?(view, "#command-switch-#{by_hand.id}")
    refute has_element?(view, "#command-next-#{by_hand.id}")

    view |> element("#schedules-filters") |> render_change(%{"state" => "attention"})
    render_async(view)
    assert rows(view) == ["command-#{failing.id}"]

    view |> element("#schedules-filters") |> render_change(%{"state" => "", "agent" => pm.id})
    render_async(view)
    assert rows(view) == ["command-#{failing.id}", "routine-#{prompt.id}"]

    render_hook(view, "clear_filters", %{})
    DomainFocus.set(:personal)
    render_async(view)
    assert "command-#{fresh.id}" in rows(view)
    refute "command-#{failing.id}" in rows(view)
  end

  test "Run now starts one run, the row follows it, and Stop asks before it stops",
       %{conn: conn} do
    routine = command!()
    view = open(conn)

    view |> element("#command-run-#{routine.id}") |> render_click()

    assert has_element?(
             view,
             "#command-toast",
             "Started. What it has to say waits for you on Home."
           )

    assert [%Run{trigger: "manual", finished_at: nil} = run] = CommandRoutines.runs(routine.id)

    becomes!(view, run, %{boot_id: "b", pid: 4711})
    assert has_element?(view, "#command-state-#{routine.id} [data-lamp=live]", "Running")
    refute has_element?(view, "#command-run-#{routine.id}")

    line = {:command_log, run.id, "Checked 3 of 12"}
    Phoenix.PubSub.broadcast(Ontic.PubSub, CommandRoutines.topic(), line)
    assert has_element?(view, "#command-state-#{routine.id}", "Checked 3 of 12")

    # A page that has not heard of the run yet still starts no second one.
    render_hook(view, "run_command", %{"id" => routine.id})
    assert has_element?(view, "#command-toast", "It is already running.")
    assert [_one] = CommandRoutines.runs(routine.id)

    stop = "#command-stop-#{routine.id}"
    question = "Stop Nightly tests? It gets 30 seconds to clean up."
    assert has_element?(view, "#{stop}[data-confirm='#{question}']")
    assert menu(view, routine) =~ "command-stop-#{routine.id}"

    view |> element(stop) |> render_click()
    refreshed(view)
    assert %Run{stop_requested_at: %DateTime{}, stopped_by: "owner"} = Repo.reload!(run)
    assert has_element?(view, "#{stop}[disabled]")
    assert has_element?(view, "#command-state-#{routine.id}", "Stopping")

    becomes!(view, run, %{finished_at: DateTime.utc_now(), outcome: "stopped"})
    assert has_element?(view, "#command-state-#{routine.id}", "Stopped by you")
    assert has_element?(view, "#command-run-#{routine.id}")
  end

  test "a routine pauses and resumes in place, and a run that goes on finishes first",
       %{conn: conn} do
    routine = command!()
    view = open(conn)
    switch = "#command-switch-#{routine.id}"

    view |> element(switch) |> render_click()
    refreshed(view)
    assert %{enabled: false, paused_by: "owner", next_run_at: nil} = Repo.reload!(routine)
    assert has_element?(view, "#{switch}[aria-checked=false]")
    assert has_element?(view, "#command-next-#{routine.id}", "Paused")
    refute has_element?(view, "#command-toast")

    assert menu(view, routine) =~ "Resume schedule"
    pick(view, "Resume schedule")
    refreshed(view)
    assert %{enabled: true, next_run_at: %DateTime{}} = Repo.reload!(routine)

    run!(routine, %{pid: 4711})
    view |> element(switch) |> render_click()

    assert has_element?(
             view,
             "#command-toast",
             "Paused. The run that is going on finishes first."
           )
  end

  test "the row's menu acts on it, and Delete leaves Undo", %{conn: conn} do
    routine = command!()
    by_hand = command!(%{"name" => "Restore staging", "cron" => nil})
    view = open(conn)

    refute menu(view, by_hand) =~ "Pause schedule"

    html = menu(view, routine)
    for item <- ["Open", "Run now", "Pause schedule", "Copy command"], do: assert(html =~ item)

    pick(view, "Edit schedule")
    assert has_element?(view, "#command-form-sheet #command_name[value='Nightly tests']")
    view |> element("#command-cancel") |> render_click()
    refute has_element?(view, "#command-form-sheet")

    menu(view, routine)
    pick(view, "Delete schedule")
    refreshed(view)
    refute has_element?(view, "#command-#{routine.id}")
    assert has_element?(view, "#schedule-undo-toast", "Deleted Nightly tests.")

    view |> element("#schedule-undo-toast button", "Undo") |> render_click()
    refreshed(view)
    assert has_element?(view, "#command-#{routine.id}")
    refute has_element?(view, "#schedule-undo-toast")

    run!(routine, %{pid: 4711})
    CommandRoutines.broadcast(routine.id, nil)
    refreshed(view)
    assert menu(view, routine) =~ "Stop and delete"
  end
end
