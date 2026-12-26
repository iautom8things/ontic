defmodule OnticWeb.CommandRoutineLiveTest do
  # /schedules/commands/:id (ontic.web.shell.req.command_routine_page): a command
  # routine, its runs, and the log of the picked one while it grows.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages

  import Phoenix.LiveViewTest

  alias Ontic.{Agents, CommandRoutines, Repo, ToolsHelpers}
  alias Ontic.CommandRoutines.{Exec, Routine, Run}
  alias OnticWeb.PageBudget

  @page [
    "ontic.command_routines.req.page",
    "ontic.web.shell.req.command_routine_page"
  ]

  setup :register_and_log_in_owner

  setup do
    ToolsHelpers.clean_secrets(%{})
    %{pm: Agents.get("triage-pm")}
  end

  defp routine!(attrs \\ %{}) do
    Repo.insert!(
      struct!(
        Routine,
        Map.merge(
          %{
            name: "Nightly tests",
            script: "make deps\nmake test",
            folder: "~/dev/app",
            environment: "CI=1",
            cron: "47 4 * * *",
            next_run_at: DateTime.add(DateTime.utc_now(), 2, :day),
            domain: :personal
          },
          Map.new(attrs)
        )
      )
    )
  end

  # A run that started `ago` minutes before now.
  defp run!(routine, ago, attrs) do
    started_at = DateTime.add(DateTime.utc_now(), -ago, :minute)

    fields =
      routine
      |> Map.take([:name, :script, :folder, :environment, :time_limit_minutes, :retries])
      |> Map.merge(%{
        id: Ecto.UUID.generate(version: 7),
        routine_id: routine.id,
        trigger: "scheduled",
        started_at: started_at,
        inserted_at: started_at
      })

    Repo.insert!(struct!(Run, Map.merge(fields, Map.new(attrs))))
  end

  # One that took five minutes.
  defp ended!(routine, ago, outcome, attrs \\ %{}) do
    started_at = DateTime.add(DateTime.utc_now(), -ago, :minute)

    ended = %{
      outcome: outcome,
      # The end of a run cuts its environment to the names.
      environment: "CI",
      started_at: started_at,
      finished_at: DateTime.add(started_at, 5, :minute)
    }

    run!(routine, ago, Map.merge(ended, Map.new(attrs)))
  end

  defp log!(run, lines) do
    dir = Exec.dir(run.id, run.attempt)
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "output.log"), Enum.map(lines, &[&1, "\n"]), [:append])
    run
  end

  defp grew(run),
    do:
      Phoenix.PubSub.broadcast(Ontic.PubSub, CommandRoutines.topic(), {:command_log, run.id, ""})

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  defp words(view, selector),
    do: view |> element(selector) |> render() |> text() |> String.split() |> Enum.join(" ")

  defp text(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.text()

  defp log_lines(view) do
    for line <- view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("[data-line]"),
        do: line |> LazyHTML.text() |> String.trim_trailing("\n")
  end

  @tag spec: @page
  test "a routine without a time and without a run says so and shows what it runs", %{conn: conn} do
    view = open(conn, Routine.path(routine!(cron: nil, next_run_at: nil)))

    assert has_element?(view, "#page-head h1", "Nightly tests")
    assert words(view, "#command-facts") =~ "Only when started · tells you on Home"
    assert words(view, "#command-author") == "Written by you"
    assert words(view, "#command-no-runs") == "No runs yet. Run now starts one."
    assert has_element?(view, "#command-what-runs-start", "make deps")
    assert has_element?(view, "#command-run-now")

    for absent <- ~w(#command-switch #command-stop #command-strip #command-failing),
        do: refute(has_element?(view, absent))
  end

  @tag spec: @page
  test "a failure reads from the top: since when, the last good run, the last lines and what ran",
       %{conn: conn, pm: pm} do
    now = DateTime.utc_now()

    routine =
      routine!(
        agent_id: pm.id,
        proposed_by_agent_id: pm.id,
        failing_since: DateTime.add(now, -30, :hour),
        failed_runs: 2,
        failure_told_at: DateTime.add(now, -30, :hour),
        last_success_at: DateTime.add(now, -50, :hour)
      )

    good = ended!(routine, 50 * 60, "ok")
    ended!(routine, 30 * 60, "failed", exit_code: 1, reason: "Exit code 1.")

    failed =
      routine
      |> ended!(10, "failed",
        exit_code: 1,
        reason: "Exit code 1.",
        last_line: "2 suites failed",
        script: "make old"
      )
      |> log!(["suite 1 ok", "2 suites failed"])

    view = open(conn, Routine.path(routine))

    assert words(view, "#command-facts") =~ "Daily at 04:47 · next on "
    assert words(view, "#command-facts") =~ "tells Triage PM"
    assert words(view, "#command-author") =~ "Written by Triage PM, approved "

    assert words(view, "#command-failing-message") =~
             ~r/^Failing since .+, 2 runs in a row\. Last good run /

    assert has_element?(view, "#command-failing-diagnose")
    # The strip above has it, so the run itself does not offer it twice.
    refute has_element?(view, "#command-run-diagnose")

    assert words(view, "#command-run-state") =~ ~r/^Failed .+ after 5:00\. Exit code 1$/
    assert words(view, "#command-run-last-line") == "2 suites failed"
    assert List.last(log_lines(view)) == "2 suites failed"

    assert words(view, "#command-run-told") =~
             ~r/^Triage PM was told .+, so nobody was told again$/

    assert has_element?(view, "#command-what-ran-start", "make old")
    assert has_element?(view, "#command-what-ran-changed")

    assert [_, _, _] =
             view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("#command-strip a")
             |> Enum.to_list()

    assert has_element?(view, "#command-run-#{failed.id}[aria-current=true]")

    view |> element("#command-strip-#{good.id}") |> render_click()
    assert_patch(view, Run.path(good))
    render_async(view)

    assert words(view, "#command-run-state") =~ "Finished"
    assert words(view, "#command-run-told") == "Nothing to report. No agent was started."
    assert has_element?(view, "#command-run-#{good.id}[aria-current=true]")
  end

  @tag spec: @page
  test "the log grows line by line, waits while the reader is not at its end and shows more on demand",
       %{conn: conn} do
    run = routine!() |> run!(3, pid: 4711) |> log!(Enum.map(1..250, &"line #{&1}"))
    view = open(conn, Run.path(run))

    assert words(view, "#command-run-state") =~ "Running for 3:0"
    assert has_element?(view, "[data-following=true]")
    assert length(log_lines(view)) == 200
    assert List.last(log_lines(view)) == "line 250"

    # One new line sends that line and the places of the others, not their text.
    log!(run, ["one more"])
    cost = PageBudget.action(view, fn -> grew(run) end)
    assert List.last(log_lines(view)) == "one more"
    assert cost.sql == 0
    assert cost.diff_bytes < 5_000

    render_hook(element(view, "[data-follow-event]"), "log_follow", %{"following" => false})
    log!(run, ["unseen"])
    grew(run)
    render_async(view)
    refute "unseen" in log_lines(view)

    view |> element("[data-log-box] button", "Show earlier lines") |> render_click()
    render_async(view)
    assert "line 1" in log_lines(view)
    refute has_element?(view, "[data-log-box] button", "Show earlier lines")

    render_hook(element(view, "[data-follow-event]"), "log_follow", %{"following" => true})
    log!(run, ["the end"])
    grew(run)
    render_async(view)
    assert List.last(log_lines(view)) == "the end"
  end

  @tag spec: @page
  test "a run that waits for its next try shows the log of the last one", %{conn: conn} do
    routine = routine!(retries: 2)
    log!(run!(routine, 9, finished_at: DateTime.utc_now(), outcome: "ok"), ["another run"])

    waiting =
      run!(routine, 4,
        attempt: 2,
        retry_at: DateTime.add(DateTime.utc_now(), 1, :minute),
        exit_code: 7
      )

    log!(%{waiting | attempt: 1}, ["could not connect"])
    view = open(conn, Routine.path(routine))

    assert words(view, "#command-run-state") =~ ~r/^Try 1 failed with exit code 7\. Next try /
    assert "could not connect" in log_lines(view)
  end

  @tag spec: @page
  test "one line says who heard about a run, with the button that goes with it", %{
    conn: conn,
    pm: pm
  } do
    routine = routine!(agent_id: pm.id)
    now = DateTime.utc_now()

    for {attrs, told, button} <- [
          {%{tell: "pending", result: "News"}, "Sending it to Triage PM", nil},
          {%{tell: "sent", result: "News", told_at: now, tell_thread_id: pm.id},
           "Triage PM got it at", "#command-run-thread"},
          {%{tell: "same", result: "News"}, "Same text as before, so nobody was told",
           "#command-run-send"},
          {%{tell: "home", result: "News"}, "Waiting for you on Home", nil},
          {%{tell: "failed", result: "News", tell_error: "Its chat was archived."},
           "Could not reach Triage PM, so it is on Home. (Its chat was archived)",
           "#command-run-send"},
          {%{trigger: "test"}, "A test tells nobody.", nil}
        ] do
      run = ended!(routine, 10, "ok", attrs)
      view = open(conn, Run.path(run))
      assert words(view, "#command-run-told") =~ told
      if attrs[:result], do: assert(has_element?(view, "#command-run-result", "News"))

      for selector <- ~w(#command-run-thread #command-run-send),
          do: assert(has_element?(view, selector) == (selector == button))
    end
  end

  @tag spec: @page
  test "what a run lived through and who started it stand under its state", %{conn: conn, pm: pm} do
    run =
      run!(routine!(retries: 2, environment: "CI=1"), 100,
        pid: 1,
        attempt: 2,
        trigger: "agent",
        asked_by_agent_id: pm.id,
        restarts: 2,
        slots_passed: 3
      )

    view = open(conn, Run.path(run))
    assert words(view, "#command-run-facts") =~ "By Triage PM · Try 2 of 3 · Started"
    assert words(view, "#command-run-restarts") == "Kept running through 2 Ontic updates."
    assert words(view, "#command-run-slots") == "3 later runs were skipped while it ran."
    assert has_element?(view, "#command-what-ran-environment", "CI=1")
    # The log said nothing since it began.
    assert words(view, "#command-log-#{run.id}-silent") =~ "No output for"
  end

  @tag spec: @page
  test "Run now, Stop, the switch and Delete act on the routine", %{conn: conn, pm: pm} do
    routine = routine!(agent_id: pm.id)
    view = open(conn, Routine.path(routine))

    view |> element("#command-run-now") |> render_click()
    assert_patch(view, Routine.path(routine))
    render_async(view)
    assert words(view, "#command-toast-text") == "Started. Triage PM hears the end as at night."
    assert words(view, "#command-run-state") == "Starting"
    assert words(view, "#command-run-facts") =~ "By you"

    assert has_element?(
             view,
             "#command-stop[data-confirm='Stop Nightly tests? It gets 30 seconds to clean up.']"
           )

    view |> element("#command-switch") |> render_click()
    render_async(view)

    assert words(view, "#command-toast-text") ==
             "Paused. The run that is going on finishes first."

    assert words(view, "#command-next") == "paused"
    assert has_element?(view, "#command-switch[aria-checked=false]")

    view |> element("#command-stop") |> render_click()
    render_async(view)
    assert words(view, "#command-run-state") =~ "Stopped by you"
    assert has_element?(view, "#command-run-now")

    {:ok, _} = CommandRoutines.delete(Repo.reload!(routine))
    render_async(view)
    assert has_element?(view, "#command-deleted")
    refute has_element?(view, "#command-run-now")
    view |> element("#command-restore") |> render_click()
    render_async(view)
    refute has_element?(view, "#command-deleted")
  end

  @tag spec: @page
  test "a pause by an agent keeps its note, and a link to a run that is gone shows the newest", %{
    conn: conn,
    pm: pm
  } do
    routine =
      routine!(
        enabled: false,
        next_run_at: nil,
        paused_by: pm.slug,
        pause_note: "the backup is done"
      )

    run = ended!(routine, 10, "ok")
    view = open(conn, Routine.path(routine) <> "?run=" <> Ecto.UUID.generate())

    assert words(view, "#command-next") == "paused by Triage PM: the backup is done"
    assert has_element?(view, "#command-run[data-run='#{run.id}']")

    assert words(view, "#command-run-gone") ==
             "That run is no longer kept. This is the newest one."

    gone = open(conn, "/schedules/commands/not-an-id")
    assert words(gone, "#command-gone-text") =~ "This routine is gone."
  end
end
