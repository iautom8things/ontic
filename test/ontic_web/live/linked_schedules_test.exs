defmodule OnticWeb.LinkedSchedulesTest do
  # /schedules with the routines and watches of a linked machine. annex is a stub.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: "ontic.web.shell.req.linked_schedules"

  import Phoenix.LiveView, only: [send_update: 3]
  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.Fleet.Store
  alias Ontic.{FleetStub, ToolsHelpers}

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    ToolsHelpers.seed!()
  end

  @routine "0197a000-0000-7000-8000-000000000001"
  @command "0197a000-0000-7000-8000-000000000002"
  @run "0197a000-0000-7000-8000-000000000003"
  @watch "0197a000-0000-7000-8000-000000000004"
  @secret "0197a000-0000-7000-8000-000000000005"
  @thread "0197a000-0000-7000-8000-000000000006"

  defp rows do
    at = DateTime.utc_now()
    next = DateTime.add(at, 3600)

    schedule = %{
      id: @routine,
      name: "Morning brief",
      domain: :work,
      cron: "30 8 * * 1-5",
      delivery: :own_thread,
      enabled: true,
      next_run_at: next,
      runs_count: 3,
      inserted_at: at
    }

    %{
      routines: [
        %{
          schedule: schedule,
          agent: "Garden PM",
          agent_slug: "garden-pm",
          project: %{slug: "garden", name: "Garden"},
          mark: %{shape: 2, hue: 3},
          last: %{id: @run, status: :sent, thread_id: @thread, started_at: at}
        },
        %{schedule: %{schedule | id: @secret, name: "Diary", domain: :personal}, agent: "Plain"}
      ],
      commands: [
        %{
          command: %{
            id: @command,
            name: "Nightly tests",
            domain: :work,
            cron: "47 4 * * *",
            enabled: true,
            next_run_at: next,
            inserted_at: at
          },
          project: nil,
          run: %{id: @run, pid: 7, started_at: at},
          runs: [%{id: @run, pid: 7, started_at: at}],
          line: "12 of 40",
          agent: %{slug: "plain", name: "Plain"}
        }
      ],
      maintenance: [
        %{key: "backup", name: "Backup", cron: "30 3 * * *", status: "done", at: at},
        %{key: "broken"},
        %{key: "protocol", name: "Protocol check", cron: "0 4 * * *", status: "stuck", at: at}
        |> Map.put(:error, "A login did not answer.")
      ],
      watches: [
        %{
          watch: %{
            id: @watch,
            kind: :interval,
            status: :active,
            domain: :work,
            label: "Look at the deploy",
            interval_seconds: 3600,
            next_run_at: next
          },
          name: "Garden PM",
          thread: "garden-pm"
        }
      ]
    }
  end

  @pr %{
    "id" => "pw-1",
    "repo_slug" => "northwind/billing",
    "pr_number" => 314,
    "domain" => "work",
    "target_kind" => "agent",
    "target_ref" => "garden-pm",
    "target_name" => "Garden PM",
    "target_slug" => "garden-pm",
    "target_agent" => %{"slug" => "garden-pm", "name" => "Garden PM"},
    "status" => "active",
    "checks_count" => 41,
    "checks_since" => "2026-12-09T08:00:00.000000Z"
  }

  # What a machine tells of the test of a draft. One with an outcome is over.
  defp tested(more \\ %{}) do
    at = DateTime.utc_now()
    run = Map.merge(%{id: @run, trigger: "test", pid: 7, started_at: at, inserted_at: at}, more)
    run = if run[:outcome], do: Map.put(run, :finished_at, DateTime.add(at, 12)), else: run

    %{
      "test" => "pass-1",
      "run" => run,
      "log" => %{text: "Compiling 4 files", more: false, cut: false, bytes: 17, at: at}
    }
  end

  defp annex!(capabilities, reply \\ {200, %{"done" => true}}, leads \\ [], why_not \\ nil) do
    test = self()
    snapshot = %{"capabilities" => capabilities, "pr_watches" => [@pr], "leads" => leads}

    FleetStub.online!("annex", snapshot, fn
      %{method: "GET", request_path: "/peer/v1/operator/schedules"} = conn ->
        Req.Test.json(conn, rows())

      %{method: "GET", request_path: "/peer/v1/operator/schedules/routines/" <> @routine} = conn ->
        run = %{id: @run, status: "sent", trigger: "manual", started_at: DateTime.utc_now()}
        schedule = %{name: "Morning brief", cron: "30 8 * * 1-5", agent_id: @thread}
        schedule = Map.put(schedule, :delivery, "own_thread")
        runs = [run, %{status: "sent"}]
        Req.Test.json(conn, %{prompt: "Say what is new.", runs: runs, schedule: schedule})

      %{method: "GET", request_path: "/peer/v1/operator/schedules/choices"} = conn ->
        agent = %{id: @thread, slug: "garden-pm", name: "Garden PM", domain: "work"}
        private = %{id: @secret, slug: "diary-pm", name: "Diary PM", domain: "personal"}

        why_not = if is_function(why_not), do: why_not.(), else: why_not

        Req.Test.json(conn, %{
          agents: [agent, private],
          default: @thread,
          why_not: why_not,
          both_domains: false,
          tests: capabilities["tests"] != false
        })

      %{method: "GET", request_path: "/peer/v1/operator/schedules/test"} = conn ->
        send(test, {:looked, Plug.Conn.fetch_query_params(conn).query_params})
        Req.Test.json(conn, tested(%{outcome: "ok", exit_code: 0, result: "1 test is slow"}))

      %{method: "POST"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:tapped, conn.request_path, Jason.decode!(body)})
        {status, answer} = if is_function(reply), do: reply.(), else: reply
        conn |> Plug.Conn.put_status(status) |> Req.Test.json(answer)

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)
  end

  defp open(conn) do
    {:ok, view, _html} = live(conn, "/schedules")
    settle(view)
  end

  # The machine's answer reads the page once more.
  defp settle(view) do
    render_async(view)
    render_async(view)
    view
  end

  test "a linked routine is asked in the thread of its last run, and a watch where it wakes", %{
    conn: conn
  } do
    annex!(%{"schedules" => true})
    view = open(conn)

    for {button, title, slug} <- [
          {"#routine-ask-annex--#{@routine}", "Ask Garden PM", @thread},
          {"#watch-ask-annex--#{@watch}", "Ask Garden PM", "garden-pm"},
          {"#pr-watch-ask-annex--pw-1", "Ask Garden PM", "garden-pm"}
        ] do
      view |> element(button) |> render_click()
      assert has_element?(view, "#shell-ask-title", title)
      view |> element("#shell-ask-form") |> render_submit(%{"text" => "Well?"})
      path = "/peer/v1/operator/threads/#{slug}/send"
      assert_receive {:tapped, ^path, %{"text" => "Well?" <> _}}
      render_async(view, 2_000)
      view |> element("#shell-ask-close") |> render_click()
    end

    # An older Ontic does not say whom a command routine tells.
    refute has_element?(view, "#command-ask-annex--#{@command}")
  end

  test "its rows stand in the same lists with its name, and only what works from here", %{
    conn: conn
  } do
    annex!(%{"schedules" => true})
    view = open(conn)

    routine = "#routines-list #routine-annex--#{@routine}"
    assert has_element?(view, routine <> " [data-instance=annex]")
    assert has_element?(view, routine, "Morning brief")
    assert has_element?(view, routine <> " a[href='/instances/annex/chat/#{@thread}']", "Sent")
    assert has_element?(view, "#routine-edit-annex--#{@routine}")
    assert has_element?(view, "#schedules-zones", "keeps that machine's time")
    refute render(view) =~ "Diary"

    command = "#routines-list #command-annex--#{@command}"
    assert has_element?(view, command <> " [data-instance=annex]")
    assert has_element?(view, command, "12 of 40")
    page = "/instances/annex/schedules/commands/#{@command}"
    assert has_element?(view, "#command-open-annex--#{@command}[href='#{page}']", "Nightly tests")
    assert has_element?(view, "#command-strip-annex--#{@command} a[href='#{page}?run=#{@run}']")
    assert has_element?(view, "#command-edit-annex--#{@command}")
    assert has_element?(view, "#command-stop-annex--#{@command}", "Stop")

    watch = "#agent-watches-list #watch-annex--#{@watch}"
    assert has_element?(view, watch <> " [data-instance=annex]")

    assert has_element?(
             view,
             "#watch-open-annex--#{@watch}[href='/instances/annex/chat/garden-pm']"
           )

    assert has_element?(view, "#pr-watches-list #pr-watch-annex--pw-1 [data-instance=annex]")

    render_hook(view, "ctx_open", %{"row" => "routine-annex--" <> @routine})
    assert has_element?(view, "#schedules-ctx-menu", "Run now")

    for pick <- ["Run history", "Edit schedule", "Delete schedule"],
        do: assert(has_element?(view, "#schedules-ctx-menu", pick))

    # The script does not come with a row.
    render_hook(view, "ctx_open", %{"row" => "command-annex--" <> @command})
    refute has_element?(view, "#schedules-ctx-menu", "Copy command")
  end

  describe "writing one there" do
    @describetag spec: "ontic.web.shell.req.linked_schedule_edits"
    @edits %{"schedules" => true, "schedule_details" => true, "schedule_edits" => true}

    defp saves(fields),
      do: {200, %{"saved" => Map.merge(%{"id" => @routine, "name" => "Morning"}, fields)}}

    test "Edit opens with what that machine holds, and only the change goes there", %{conn: conn} do
      annex!(@edits, saves(%{}))
      view = open(conn)
      view |> element("#routine-edit-annex--#{@routine}") |> render_click()
      render_async(view)
      assert has_element?(view, "#schedule-there", "It runs on annex")
      assert has_element?(view, "#schedule_name[value='Morning brief']")
      assert has_element?(view, "#schedule-agent", "Garden PM")
      refute has_element?(view, "#schedule-machine")

      view |> element("#schedule-form") |> render_submit(%{"schedule" => %{"name" => "Morning"}})
      assert_receive {:tapped, "/peer/v1/operator/schedules", sent}
      assert %{"action" => "save", "kind" => "routine", "id" => @routine} = sent
      assert sent["attrs"] == %{"name" => "Morning"}
      settle(view)
      assert has_element?(view, "#command-toast", "Saved Morning on annex.")
      refute has_element?(view, "#schedule-form")
    end

    test "what that machine refuses stands at its field", %{conn: conn} do
      refused = %{"refused" => %{"fields" => %{"name" => "Use a shorter name."}}}
      annex!(@edits, {200, refused})
      view = open(conn)
      view |> element("#routine-edit-annex--#{@routine}") |> render_click()
      render_async(view)
      view |> element("#schedule-form") |> render_submit(%{"schedule" => %{"name" => "Long"}})
      render_async(view)
      assert has_element?(view, "#schedule-form", "Use a shorter name.")
      refute has_element?(view, "#schedule-save[disabled]")
    end

    test "New schedule picks the machine, then one of its agents", %{conn: conn} do
      annex!(@edits, saves(%{}))
      view = open(conn)
      view |> element("#schedule-new") |> render_click()

      view
      |> element("#schedule-form")
      |> render_change(%{"schedule" => %{"machine" => "annex", "name" => "Water"}})

      render_async(view)
      assert has_element?(view, "#schedule-agent", "Garden PM")
      refute has_element?(view, "#schedule-agent", "Diary PM")

      fields = %{"machine" => "annex", "name" => "Water", "prompt" => "Water it."}
      view |> element("#schedule-form") |> render_submit(%{"schedule" => fields})
      assert_receive {:tapped, _path, %{"id" => nil, "attrs" => attrs}}
      assert %{"name" => "Water", "prompt" => "Water it.", "agent_id" => @thread} = attrs
      settle(view)
      assert Ontic.Schedules.list() == []
    end

    defp new_command(view, fields) do
      view |> element("#schedule-new") |> render_click()
      view |> element("#schedule-kind-command") |> render_click()
      change = &(view |> element("#command-form") |> render_change(%{"command" => &1}))
      change.(%{"machine" => "annex"})
      render_async(view)
      change.(Map.merge(%{"machine" => "annex"}, fields))
    end

    test "Test sends the draft of a command there, shows how it went, and Save keeps the test",
         %{conn: conn} do
      annex!(@edits, {200, Map.merge(tested(), elem(saves(%{}), 1))})
      view = open(conn)
      new_command(view, %{"script" => "make test", "name" => "Tests"})
      assert has_element?(view, "#command-test", "on annex")

      view |> element("#command-test-run") |> render_click()
      assert_receive {:tapped, "/peer/v1/operator/schedules", sent}
      assert %{"action" => "test", "kind" => "command", "id" => nil} = sent
      assert %{"script" => "make test", "name" => "Make test"} = sent["attrs"]
      render_async(view)
      assert has_element?(view, "#command-test-state [data-lamp=live]", "Testing for")
      assert has_element?(view, "#command-test-run[disabled]")
      assert has_element?(view, "#command-test-log", "Compiling 4 files")
      # The file is on that machine.
      refute has_element?(view, "#command-test-log-copy-path")

      # The form asks once a second. The test does not wait for it.
      sheet = OnticWeb.CommandSheet
      send_update(view.pid, sheet, id: sheet.id(), heard: {:look_there, "pass-1"})
      render(view)
      render_async(view)
      assert_receive {:looked, %{"test" => "pass-1"}}
      assert has_element?(view, "#command-test-state [data-lamp=done]", "It worked.")
      assert has_element?(view, "#command-test-said", "1 test is slow")

      view |> element("#command-form") |> render_submit(%{"command" => %{"name" => "Tests"}})
      assert_receive {:tapped, _path, %{"action" => "save", "tests" => ["pass-1"]}}
      settle(view)
      assert Ontic.Repo.all(Ontic.CommandRoutines.Run) == []
    end

    test "closing the form stops a test that runs there", %{conn: conn} do
      annex!(@edits, {200, tested()})
      view = open(conn)
      new_command(view, %{"script" => "sleep 600"})
      view |> element("#command-test-run") |> render_click()
      render_async(view)
      assert_receive {:tapped, _path, %{"action" => "test"}}
      view |> element("#command-cancel") |> render_click()
      assert_receive {:tapped, _path, %{"action" => "stop_test", "test" => "pass-1"}}
      refute has_element?(view, "#command-form")
    end

    test "a test that starts there after the form closed is stopped", %{conn: conn} do
      annex!(@edits, late({200, tested()}))
      view = open(conn)
      new_command(view, %{"script" => "sleep 600"})
      view |> element("#command-test-run") |> render_click()
      assert has_element?(view, "#command-test", "Starting it on annex")
      assert_receive {:tapped, _path, %{"action" => "test"}}
      assert_receive {:waits, there}
      view |> element("#command-cancel") |> render_click()
      refute has_element?(view, "#command-form")

      send(there, :answer)
      assert_receive {:tapped, _path, %{"action" => "stop_test", "test" => "pass-1"}}, 1_000
      assert_receive {:waits, there}
      send(there, :answer)
    end

    test "what that machine refuses to test is said", %{conn: conn} do
      annex!(@edits, {422, %{"error" => "That agent is not there any more."}})
      view = open(conn)
      new_command(view, %{"script" => "make test"})
      view |> element("#command-test-run") |> render_click()
      render_async(view)
      assert has_element?(view, "#command-test-refused", "That agent is not there any more.")
      view |> element("#command-cancel") |> render_click()
    end

    test "a machine whose Ontic is older has no Test, and the form says so", %{conn: conn} do
      annex!(Map.put(@edits, "tests", false))
      view = open(conn)
      new_command(view, %{"script" => "make test"})
      refute has_element?(view, "#command-test-run")
      assert has_element?(view, "#command-there", "annex needs an update")
    end

    # That machine answers with `answer` once the test says so.
    defp late(answer) do
      test = self()

      fn ->
        send(test, {:waits, self()})
        receive do: (:answer -> answer)
      end
    end

    defp type_here(view, name) do
      view |> element("#schedule-new") |> render_click()
      view |> element("#schedule-form") |> render_change(%{"schedule" => %{"name" => name}})
    end

    test "a save that answers late leaves a form opened since", %{conn: conn} do
      annex!(@edits, late(saves(%{})))
      view = open(conn)
      view |> element("#routine-edit-annex--#{@routine}") |> render_click()
      render_async(view)
      view |> element("#schedule-form") |> render_submit(%{"schedule" => %{"name" => "Morning"}})
      assert_receive {:waits, there}
      view |> element("#schedule-cancel") |> render_click()
      type_here(view, "Water")

      send(there, :answer)
      settle(view)
      assert has_element?(view, "#command-toast", "Saved Morning on annex.")
      assert has_element?(view, "#schedule_name[value='Water']")
    end

    test "an Edit that answers late does not take the place of a form opened since", ctx do
      annex!(@edits, {200, %{}}, [], late(nil))
      view = open(ctx.conn)
      view |> element("#routine-edit-annex--#{@routine}") |> render_click()
      assert_receive {:waits, there}
      type_here(view, "Water")

      send(there, :answer)
      settle(view)
      assert has_element?(view, "#schedule_name[value='Water']")
      refute has_element?(view, "#schedule-there")
    end

    test "a command goes back to this machine while the other one still answers", ctx do
      annex!(@edits, {200, %{}}, [], late(nil))
      view = open(ctx.conn)
      view |> element("#schedule-new") |> render_click()
      render_click(view, "pick_kind", %{"kind" => "command"})

      pick =
        &(view |> element("#command-form") |> render_change(%{"command" => %{"machine" => &1}}))

      pick.("annex")
      assert_receive {:waits, there}
      assert has_element?(view, "#command-save[disabled]")
      pick.("")
      send(there, :answer)
      settle(view)
      refute has_element?(view, "#command-save[disabled]")

      fields = %{"name" => "Copies", "script" => "true", "folder" => "~"}
      view |> element("#command-form") |> render_submit(%{"command" => fields})
      settle(view)
      assert [%{script: "true"}] = Ontic.CommandRoutines.list()
    end

    test "Delete goes there, and Undo brings it back", %{conn: conn} do
      annex!(@edits)
      view = open(conn)
      render_click(view, "delete", %{"id" => "annex--" <> @routine})
      assert_receive {:tapped, _path, %{"action" => "delete", "id" => @routine}}
      settle(view)

      assert has_element?(
               view,
               "#schedule-undo-toast, #command-toast",
               "Deleted Morning brief on annex."
             )

      render_click(view, "undo_delete_there", %{
        "machine" => "annex",
        "kind" => "routine",
        "id" => @routine
      })

      assert_receive {:tapped, _path, %{"action" => "restore", "id" => @routine}}
      settle(view)
    end

    test "a link that may start no work there says so in place of the form", %{conn: conn} do
      annex!(@edits, {200, %{}}, [], "annex lets homebox start no work there.")
      view = open(conn)
      view |> element("#command-edit-annex--#{@command}") |> render_click()
      render_async(view)
      assert has_element?(view, "#command-toast", "start no work there")
      refute has_element?(view, "#command-form")
    end

    test "an older Ontic there says that it needs an update", %{conn: conn} do
      annex!(%{"schedules" => true})
      view = open(conn)
      view |> element("#routine-edit-annex--#{@routine}") |> render_click()
      render_async(view)
      assert has_element?(view, "#command-toast", "annex runs an older Ontic")
      view |> element("#schedule-new") |> render_click()
      assert has_element?(view, "#schedule-form", "annex runs an older Ontic")
    end
  end

  test "the nightly jobs of that machine stand with the ones here", %{conn: conn} do
    annex!(%{"schedules" => true})
    view = open(conn)
    assert has_element?(view, "#maintenance-annex--backup [data-instance=annex]")
    assert has_element?(view, "#maintenance-annex--backup", "Last ran")
    refute has_element?(view, "#maintenance-not-listed")

    # An older Ontic there takes no failure from here.
    assert has_element?(view, "#maintenance-annex--protocol", "A login did not answer.")
    refute has_element?(view, "#maintenance-annex--protocol-diagnose")
  end

  @tag spec: "ontic.web.shell.req.diagnose_thread"
  test "a failed nightly job there leads to the Operator of that machine", %{conn: conn} do
    annex!(%{"schedules" => true, "diagnose" => true, "operator" => "operator"})
    view = open(conn)

    assert {:error, {:live_redirect, %{to: "/instances/annex/chat/operator?diagnose=" <> _}}} =
             view |> element("#maintenance-annex--protocol-diagnose") |> render_click()
  end

  test "Run history opens with the prompt and the runs of that machine", %{conn: conn} do
    annex!(%{"schedules" => true, "schedule_details" => true})
    view = open(conn)
    view |> element("#routine-history-annex--#{@routine}") |> render_click()
    render_async(view)
    assert has_element?(view, "#schedule-history-sheet", "Morning brief, on annex")
    assert has_element?(view, "#schedule-history-prompt", "Say what is new.")
    assert has_element?(view, "#run-#{@run}", "Run now")
  end

  test "an older Ontic there says that it needs an update to show the history", %{conn: conn} do
    annex!(%{"schedules" => true})
    view = open(conn)
    view |> element("#routine-history-annex--#{@routine}") |> render_click()
    render_async(view)
    assert has_element?(view, "#schedule-history-note", "annex runs an older Ontic")
    assert has_element?(view, "#schedule-history-note", "Update it there.")
  end

  test "a row names its project there, and the filter tells it from one here", %{conn: conn} do
    {:ok, _own} = Ontic.Projects.create(:owner, %{name: "Garden", slug: "garden", domain: :work})
    annex!(%{"schedules" => true})
    view = open(conn)

    assert has_element?(view, "#routine-annex--#{@routine} [data-origin]", "Garden")
    assert has_element?(view, "#routine-annex--#{@routine} [data-times]", "Ran 3 times")
    assert has_element?(view, "#command-annex--#{@command} [data-origin]", "No project")
    refute has_element?(view, "#command-annex--#{@command} [data-times]")

    assert has_element?(
             view,
             "#pr-watch-annex--pw-1 [data-times]",
             "Checked 41 times since Dec 9"
           )

    # A machine on an older Ontic says neither project nor age.
    refute has_element?(view, "#watch-annex--#{@watch} [data-origin]")
    assert has_element?(view, "#schedules-filters", "Garden (annex)")

    view |> element("#schedules-filters") |> render_change(%{"project" => "annex--garden"})
    settle(view)
    assert has_element?(view, "#routine-annex--#{@routine}")
    refute has_element?(view, "#command-annex--#{@command}")
    refute has_element?(view, "#watch-annex--#{@watch}")
  end

  test "a project of both machines is one choice and shows the rows of both", %{conn: conn} do
    {:ok, own} =
      Ontic.Projects.create(:owner, %{name: "Our garden", slug: "garden", domain: :work})

    agent = Ontic.Agents.get("plain")
    cron = "30 8 * * *"

    {:ok, here} =
      Ontic.Schedules.create(%{
        "name" => "Water",
        "prompt" => "Water it",
        "agent_id" => agent.id,
        "cron" => cron
      })

    here |> Ecto.Changeset.change(project_id: own.id, domain: :work) |> Ontic.Repo.update!()
    lead = %{"slug" => "garden", "name" => "Garden", "domain" => "work", "no_repo" => true}
    annex!(%{"schedules" => true}, {200, %{"done" => true}}, [lead])
    view = open(conn)

    assert has_element?(view, "#routine-annex--#{@routine} [data-origin]", "Our garden")
    refute has_element?(view, "#schedules-filters", "Garden (annex)")

    view |> element("#schedules-filters") |> render_change(%{"project" => "garden"})
    settle(view)
    assert has_element?(view, "#routine-#{here.id}")
    assert has_element?(view, "#routine-annex--#{@routine}")
    refute has_element?(view, "#command-annex--#{@command}")
  end

  defp pick_agent(view, id) do
    view |> element("#schedules-filters") |> render_change(%{"agent" => id})
    settle(view)
  end

  test "an agent of both machines shows the rows of both, and one only there is a choice", %{
    conn: conn
  } do
    annex!(%{"schedules" => true})
    view = open(conn)
    assert has_element?(view, "#schedules-filters", "Garden PM (annex)")
    refute has_element?(view, "#schedules-filters", "Plain (annex)")

    pick_agent(view, Ontic.Agents.get("plain").id)
    assert has_element?(view, "#command-annex--#{@command}")
    refute has_element?(view, "#routine-annex--#{@routine}")

    pick_agent(view, "annex--garden-pm")
    assert has_element?(view, "#routine-annex--#{@routine}")
    assert has_element?(view, "#pr-watch-annex--pw-1")
    refute has_element?(view, "#command-annex--#{@command}")
    # An older Ontic does not say whose watch it is.
    refute has_element?(view, "#watch-annex--#{@watch}")
  end

  test "the PM of a project of both machines is one agent, whatever its address", %{
    conn: conn,
    pm: pm
  } do
    {:ok, own} =
      Ontic.Projects.create(:owner, %{name: "Our garden", slug: "garden", domain: :work})

    {:ok, _own} = Ontic.Projects.update(:owner, own, %{lead_agent_id: pm.id})

    lead = %{
      "slug" => "garden",
      "domain" => "work",
      "no_repo" => true,
      "lead" => %{"slug" => "garden-pm", "name" => "Garden PM"}
    }

    annex!(%{"schedules" => true}, {200, %{"done" => true}}, [lead])
    view = open(conn)
    refute has_element?(view, "#schedules-filters", "Garden PM (annex)")

    pick_agent(view, pm.id)
    assert has_element?(view, "#routine-annex--#{@routine}")
    assert has_element?(view, "#pr-watch-annex--pw-1")
    refute has_element?(view, "#command-annex--#{@command}")
  end

  test "a tap goes to its machine and the page says what happened", %{conn: conn} do
    annex!(%{"schedules" => true})
    view = open(conn)
    path = "/peer/v1/operator/schedules"

    view |> element("#routine-switch-annex--#{@routine}") |> render_click()
    assert_receive {:tapped, ^path, %{"kind" => "routine", "id" => @routine, "action" => "off"}}

    assert eventually(
             fn -> has_element?(view, "#command-toast", "Paused Morning brief on annex.") end,
             2_000
           )

    view |> element("#command-stop-annex--#{@command}") |> render_click()

    assert_receive {:tapped, ^path,
                    %{"kind" => "command", "id" => @command, "action" => "stop", "run" => @run}}

    settle(view)

    view |> element("#watch-stop-annex--#{@watch}") |> render_click()
    assert_receive {:tapped, ^path, %{"kind" => "watch", "id" => @watch, "action" => "stop"}}
    settle(view)

    view |> element("#pr-watch-stop-annex--pw-1") |> render_click()
    assert_receive {:tapped, "/peer/v1/operator/pr_watches/stop", %{"watch_id" => "pw-1"}}
  end

  test "a refusal there reads as one here", %{conn: conn} do
    annex!(%{"schedules" => true}, {422, %{"error" => "That is not there any more."}})
    view = open(conn)
    view |> element("#routine-run-annex--#{@routine}") |> render_click()
    assert eventually(fn -> has_element?(view, "#command-toast", "not there any more") end, 2_000)
    refute has_element?(view, "#command-toast", "Started")
  end

  test "a machine on an older Ontic or out of reach says so in one line", %{conn: conn} do
    annex!(%{})
    view = open(conn)
    assert has_element?(view, "#schedules-linked-annex", "annex runs an older Ontic")
    refute has_element?(view, "#routine-annex--#{@routine}")
    assert has_element?(view, "#pr-watch-annex--pw-1")

    Store.update("annex", &%{&1 | status: :offline})
    view = open(conn)
    assert has_element?(view, "#schedules-linked-annex", "annex is out of reach")
    refute has_element?(view, "#pr-watch-annex--pw-1")
  end
end
