defmodule OnticWeb.CommandSheetTest do
  # The form of a command routine (ontic.command_routines.req.page), as Schedules
  # shows it: a script gives its name, a switch from a prompt keeps the time, errors
  # sit on their fields, and Test runs the unsaved draft.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: ["ontic.command_routines.req.page", "ontic.web.shell.req.schedules_page"]

  import Phoenix.LiveViewTest

  alias Ontic.{CommandRoutines, Repo, ToolsHelpers}
  alias Ontic.CommandRoutines.{Exec, Limits, Routine, Run}
  alias OnticWeb.CommandSheet

  setup :register_and_log_in_owner

  setup do
    Ontic.TestEnv.put(Ontic.Watches, ready: true)
    ToolsHelpers.clean_secrets(%{})
    ToolsHelpers.seed!()
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, ~p"/schedules")
    render_async(view)
    view
  end

  defp new_command(conn) do
    view = open(conn)
    view |> element("#schedule-new") |> render_click()
    view |> element("#schedule-kind-command") |> render_click()
    view
  end

  defp edit(conn, routine) do
    view = open(conn)
    view |> element("#command-edit-#{routine.id}") |> render_click()
    view
  end

  # The browser names the field that changed, which tells a typed name from a guessed one.
  defp type(view, fields) do
    for {field, _value} <- fields do
      view
      |> form("#command-form", command: fields)
      |> render_change(%{"_target" => ["command", to_string(field)]})
    end
  end

  defp click(view, selector), do: view |> element(selector) |> render_click()

  defp save(view) do
    view |> form("#command-form") |> render_submit()
    render_async(view)
  end

  defp field(view, id),
    do:
      view
      |> element(id)
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.attribute("value")
      |> List.first()

  defp command!(attrs \\ %{}) do
    attrs =
      Map.merge(
        %{
          "name" => "Nightly tests",
          "script" => "make test",
          "cron" => "47 4 * * *",
          "domain" => "work"
        },
        attrs
      )

    {:ok, routine} = CommandRoutines.create(attrs)
    routine
  end

  defp tests, do: Run |> Repo.all() |> Enum.filter(&(&1.trigger == "test"))

  # A run's Keeper writes the row and says so. No Keeper lives in a test.
  defp ends!(view, run, columns) do
    now = DateTime.utc_now()
    ended = Map.merge(%{started_at: DateTime.add(now, -12), finished_at: now}, columns)
    run |> Repo.reload!() |> Ecto.Changeset.change(ended) |> Repo.update!()
    CommandRoutines.broadcast(run.routine_id, run.id)
    heard(view)
  end

  # The page passes a message on to the form in a message of its own.
  defp heard(view) do
    render(view)
    render_async(view)
  end

  defp printed!(view, run, text) do
    dir = Exec.dir(run.id, run.attempt)
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(Path.dirname(dir)) end)
    File.write!(Path.join(dir, "output.log"), text)
    message = {:command_log, run.id, text}
    Phoenix.PubSub.broadcast(Ontic.PubSub, CommandRoutines.topic(), message)
    heard(view)
  end

  test "a script gives its name, a switch keeps the time, and Save makes the routine",
       %{conn: conn, pm: pm} do
    view = open(conn)
    click(view, "#schedule-new")
    assert has_element?(view, "#schedule-kind-prompt[aria-checked=true]")
    # The field's own script writes the hidden time.
    view |> element("#schedule-form") |> render_change(%{schedule: %{time: "04:47"}})

    click(view, "#schedule-kind-command")
    refute has_element?(view, "#schedule-sheet")
    assert has_element?(view, "#command-form-sheet[data-stand-in=schedule-sheet]")
    assert has_element?(view, "#command-preview", "Weekdays at 4:47\u00A0AM")
    assert has_element?(view, "#command-test-run[disabled]")

    type(view, %{script: "cd ~/app && mix test --stale"})
    assert field(view, "#command_name") == "Mix test"

    type(view, %{name: "Stale tests"})
    type(view, %{script: "make"})
    assert field(view, "#command_name") == "Stale tests"

    assert has_element?(view, "#command-hears", "waits for you on Home")
    refute has_element?(view, "#command_instruction")
    click(view, "#command-agent-triage-pm")
    assert has_element?(view, "#command-hears", "Triage PM gets a message")
    type(view, %{instruction: "Fix it if it is ours."})
    click(view, "#command-cadence-daily")

    save(view)
    refute has_element?(view, "#command-form-sheet")
    assert [%Routine{} = routine] = CommandRoutines.list()

    assert %{
             name: "Stale tests",
             script: "make",
             cron: "47 4 * * *",
             folder: "~",
             instruction: "Fix it if it is ours.",
             delivery: :own_thread
           } = routine

    assert routine.agent_id == pm.id
    assert has_element?(view, "#command-toast", "Saved. First run")

    click(view, "#command-toast-run")
    assert has_element?(view, "#command-toast", "Started. Triage PM hears the end as at night.")
    assert [%Run{trigger: "manual"}] = CommandRoutines.runs(routine.id)
  end

  test "back to a prompt keeps a typed name and drops a guessed one", %{conn: conn} do
    view = new_command(conn)
    type(view, %{script: "make test"})
    click(view, "#command-cadence-hourly")
    click(view, "#command-kind-prompt")
    assert has_element?(view, "#schedule-cadence-hourly[aria-checked=true]")
    assert field(view, "#schedule_name") in [nil, ""]

    view |> form("#schedule-form", schedule: %{name: "Morning tests"}) |> render_change()
    click(view, "#schedule-kind-command")
    assert field(view, "#command_name") == "Morning tests"

    # A prompt can't wait to be started, so that one pick is not kept.
    click(view, "#command-cadence-started")
    click(view, "#command-kind-prompt")
    assert has_element?(view, "#schedule-cadence-weekdays[aria-checked=true]")
  end

  test "Only when started has no time and no next run", %{conn: conn} do
    view = new_command(conn)
    type(view, %{script: "make restore"})
    click(view, "#command-cadence-started")
    assert has_element?(view, "#command-started")
    refute has_element?(view, "#command-time")

    save(view)
    assert [%Routine{cron: nil, next_run_at: nil} = routine] = CommandRoutines.list()
    assert has_element?(view, "#command-toast", "Saved. It runs when you or an agent starts it.")
    assert has_element?(view, "#command-#{routine.id}", "Only when started")
  end

  test "errors sit on their fields, the first one takes the focus and More opens for it",
       %{conn: conn} do
    view = new_command(conn)
    refute render(view) =~ "Write the command to run."

    save(view)
    assert has_element?(view, "#command-form", "Write the command to run.")
    assert has_element?(view, "#command-form", "Name the routine.")
    assert view |> element("[id^=command-spot-]") |> render() =~ "#command_script"

    type(view, %{script: "make", environment: "CI=1\nnot a variable"})
    assert has_element?(view, "#command-more", "Line 2 is not NAME=value.")
    save(view)
    assert view |> element("[id^=command-spot-]") |> render() =~ "#command_environment"
    assert view |> element("[id^=command-spot-]") |> render() =~ "#command-more:not([open])"

    type(view, %{environment: "CI=1"})
    click(view, "#command-cadence-custom")
    type(view, %{cron: "every morning"})
    assert has_element?(view, "#command-cron-error", "That schedule does not read")

    save(view)
    assert view |> element("[id^=command-spot-]") |> render() =~ "#command-cron"
    assert CommandRoutines.list() == []
  end

  test "the limit, the tries and the wait take any number", %{conn: conn} do
    view = new_command(conn)
    refute has_element?(view, "#command_retry_minutes")
    type(view, %{script: "make", time_limit_minutes: "2880", retries: "12"})
    assert has_element?(view, "#command-more", "That is 48 h.")
    type(view, %{retry_minutes: "90"})
    assert has_element?(view, "#command-more [data-detail]", "48 h limit, 12 retries")

    type(view, %{time_limit_minutes: "a while"})
    save(view)
    assert has_element?(view, "#command-more", "Give it whole minutes, 1 or more.")
    assert view |> element("[id^=command-spot-]") |> render() =~ "#command_time_limit_minutes"

    type(view, %{time_limit_minutes: "2880"})
    save(view)

    assert [%Routine{time_limit_minutes: 2880, retries: 12, retry_minutes: 90}] =
             CommandRoutines.list()
  end

  test "a folder that is not there is said and still saves", %{conn: conn} do
    view = new_command(conn)
    render_async(view)
    refute has_element?(view, "#command-folder-missing")

    type(view, %{script: "make", folder: "/no/such/folder"})
    render_async(view)

    assert has_element?(
             view,
             "#command-folder-missing",
             "That folder is not there right now."
           )

    assert has_element?(view, "#command-more [data-detail]", "/no/such/folder, 4 h limit")

    save(view)
    assert [%Routine{folder: "/no/such/folder"} = routine] = CommandRoutines.list()

    assert has_element?(edit(conn, routine), "#command-more[open]")
  end

  test "a folder check that ends after another machine was picked changes nothing" do
    # The check takes as long as the disk does, so no page can be made to wait for it here.
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, folder: nil}}
    assert CommandSheet.handle_async(:folder, {:ok, :missing}, socket) == {:noreply, socket}
  end

  test "a password is named on its field and saves only when they say so", %{conn: conn} do
    ToolsHelpers.use_secrets(impl: Ontic.FoundSecrets)
    view = new_command(conn)
    type(view, %{script: "curl -H ghp_abc"})
    save(view)
    assert has_element?(view, "#command-secret", "This looks like a password.")
    assert CommandRoutines.list() == []

    type(view, %{name: "Call home"})
    refute has_element?(view, "#command-secret")

    save(view)
    click(view, "#command-save-anyway")
    assert [%Routine{name: "Call home"}] = CommandRoutines.list()
  end

  test "Test runs the draft, shows its log and what it would tell, and Save keeps the test",
       %{conn: conn} do
    view = new_command(conn)
    type(view, %{script: "make test", name: "Tests"})
    click(view, "#command-test-run")

    assert [%Run{routine_id: nil, script: "make test", finished_at: nil} = run] = tests()
    assert has_element?(view, "#command-test-state [data-lamp=live]", "Testing for")
    assert has_element?(view, "#command-test-run[disabled]")
    assert CommandRoutines.list() == []

    printed!(view, run, "Compiling 4 files\n")
    assert has_element?(view, "#command-test-log", "Compiling 4 files")

    ends!(view, run, %{outcome: "ok", exit_code: 0, result: "1 test is slow"})
    assert has_element?(view, "#command-test-state [data-lamp=done]", "It worked.")
    assert has_element?(view, "#command-test-state", "12s, exit code 0.")
    assert has_element?(view, "#command-test-said", "It would tell you on Home:")
    assert has_element?(view, "#command-test-said", "1 test is slow")
    assert has_element?(view, "#command-test-printed", "Compiling 4 files")

    type(view, %{script: "make test lint"})
    refute has_element?(view, "#command-test-state")

    save(view)
    assert [%Routine{} = routine] = CommandRoutines.list()
    assert Enum.map(CommandRoutines.runs(routine.id), & &1.id) == [run.id]
  end

  test "a quiet test says so, and an agent's is shown as the agent would read it",
       %{conn: conn} do
    view = new_command(conn)
    type(view, %{script: "make test"})
    click(view, "#command-test-run")
    [quiet] = tests()
    ends!(view, quiet, %{outcome: "ok", exit_code: 0})
    assert has_element?(view, "#command-test-said", "It had nothing to say.")

    click(view, "#command-agent-triage-pm")
    click(view, "#command-test-run")
    [told] = tests() -- [Repo.reload!(quiet)]
    ends!(view, told, %{outcome: "ok", exit_code: 0, result: "1 test is slow"})
    assert has_element?(view, "#command-test-said", "It would tell Triage PM:")
    assert has_element?(view, "#command-test-said", "1 test is slow")
  end

  test "a test that fails says why and stays while they fix it", %{conn: conn} do
    view = new_command(conn)
    type(view, %{script: "deps-audit"})
    click(view, "#command-test-run")
    [run] = tests()
    printed!(view, run, "deps-audit: command not found\n")
    ends!(view, run, %{outcome: "failed", exit_code: 127, reason: "Exit code 127."})

    assert has_element?(
             view,
             "#command-test-state [data-lamp=stuck]",
             "It failed with exit code 127."
           )

    assert has_element?(view, "#command-test-state", "A program was not found.")
    assert has_element?(view, "#command-test-path li", "/usr/bin")
    assert has_element?(view, "#command-test-log", "deps-audit: command not found")

    type(view, %{script: "mix deps.audit"})
    assert has_element?(view, "#command-test-state", "It failed with exit code 127.")
  end

  test "a test that can't start says why", %{conn: conn} do
    routine = command!()
    {:ok, run} = CommandRoutines.run_now(routine, :owner)
    view = edit(conn, routine)
    assert has_element?(view, "#command-delete", "Stop and delete")
    click(view, "#command-test-run")

    assert has_element?(
             view,
             "#command-test-refused",
             "It is running now. Stop it first or wait."
           )

    ends!(view, run, %{outcome: "ok", exit_code: 0})
    assert has_element?(view, "#command-delete", "Delete")
    refute has_element?(view, "#command-delete", "Stop and delete")

    type(view, %{script: "make", environment: "not a variable"})
    click(view, "#command-test-run")
    assert has_element?(view, "#command-more", "Line 1 is not NAME=value.")
    assert tests() == []

    Ontic.TestEnv.put(:start_background, :stage)
    type(view, %{environment: ""})
    click(view, "#command-test-run")
    assert has_element?(view, "#command-test-refused", "This Ontic only shows what is there")
  end

  test "Stop and whatever closes the form stop the test", %{conn: conn} do
    view = new_command(conn)
    type(view, %{script: "sleep 60"})
    click(view, "#command-test-run")
    [run] = tests()
    run |> Ecto.Changeset.change(boot_id: "b", pid: 4711) |> Repo.update!()
    CommandRoutines.broadcast(nil, run.id)
    heard(view)

    click(view, "#command-test-stop")
    heard(view)
    assert has_element?(view, "#command-test-state", "Stopping")
    assert %{stop_requested_at: %DateTime{}} = Repo.reload!(run)

    ends!(view, run, %{outcome: "stopped", stopped_by: "owner"})
    assert has_element?(view, "#command-test-state", "You stopped it.")

    click(view, "#command-test-run")
    [second] = Enum.filter(tests(), &Run.open?/1)
    click(view, "#command-cancel")
    refute has_element?(view, "#command-form-sheet")
    refute Run.open?(Repo.reload!(second))
  end

  test "a tap beside a form that is not saved asks, and a saved one closes", %{conn: conn} do
    routine = command!()
    view = edit(conn, routine)
    assert has_element?(view, "#command-kind-prompt[disabled]")

    type(view, %{script: "make test lint"})
    sheet = with_target(view, "#command-sheet")
    render_click(sheet, "dismiss", %{})
    assert has_element?(view, "#command-leave", "This command is not saved.")
    click(view, "#command-leave button:last-child")
    refute has_element?(view, "#command-leave")

    save(view)
    assert %{script: "make test lint", cron: "47 4 * * *"} = Repo.reload!(routine)

    click(view, "#command-edit-#{routine.id}")
    view |> with_target("#command-sheet") |> render_click("dismiss", %{})
    refute has_element?(view, "#command-form-sheet")
  end

  test "Delete in the form leaves Undo", %{conn: conn} do
    routine = command!()
    view = edit(conn, routine)
    click(view, "#command-delete")
    refute has_element?(view, "#command-form-sheet")
    assert has_element?(view, "#schedule-undo-toast", "Deleted Nightly tests.")
    click(view, "#schedule-undo-toast button[phx-click=undo_delete_command]")
    assert %{deleted_at: nil} = Repo.reload!(routine)
  end

  test "a name comes from the words of a script that do something" do
    for {script, name} <- [
          {"make test", "Make test"},
          {"cd ~/app && mix test --stale", "Mix test"},
          {"#!/usr/bin/env bash\nset -euo pipefail\nexport CI=1\n\nmix deps.audit",
           "Mix deps.audit"},
          {"# Photos\n~/bin/backup-photos.sh ~/Pictures", "Backup-photos"},
          {"CI=1 make lint", "Make lint"},
          {"for p in a b; do\n  curl -s x\ndone", "Curl"},
          {"echo hello", "Echo hello"},
          {"\n  \n", ""}
        ] do
      assert CommandSheet.name_from(script) == name
    end

    assert String.length(CommandSheet.name_from(String.duplicate("a", 500))) ==
             Limits.name_characters()
  end

  test "what the page says after a save depends on what the routine does next" do
    now = ~U[2026-12-26 09:00:00Z]
    next = Ontic.Stamp.at(DateTime.add(now, 3600), now)
    routine = %Routine{cron: "0 10 * * *", next_run_at: DateTime.add(now, 3600)}
    ended = %Run{trigger: "scheduled", finished_at: now}

    assert CommandSheet.saved_words(routine, nil, now) == "Saved. First run #{next}."
    assert CommandSheet.saved_words(routine, ended, now) == "Saved. Next run #{next}."

    assert CommandSheet.saved_words(routine, %{ended | trigger: "test"}, now) ==
             "Saved. First run #{next}."

    assert CommandSheet.saved_words(%{routine | enabled: false}, nil, now) ==
             "Saved. It is paused."

    assert CommandSheet.saved_words(%{routine | cron: nil}, nil, now) ==
             "Saved. It runs when you or an agent starts it."

    assert CommandSheet.saved_words(routine, %Run{}, now) ==
             "Saved. The run that is going on keeps the old command."
  end
end
