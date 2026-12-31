defmodule OnticWeb.LinkedCommandTest do
  # /instances/:instance/schedules/commands/:id: a command of a linked machine with its runs and
  # its log. annex is a stub that answers what OnticWeb.LinkedSchedules.told_command/3 would.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_pages
  @moduletag spec: [
               "ontic.web.shell.req.linked_schedules",
               "ontic.web.shell.req.command_routine_page"
             ]

  import Phoenix.LiveViewTest

  alias Ontic.FleetStub

  setup :register_and_log_in_owner

  setup do
    FleetStub.use_stub!()
    :ok
  end

  @command "0197a000-0000-7000-8000-000000000002"
  @run "0197a000-0000-7000-8000-000000000003"
  @old "0197a000-0000-7000-8000-000000000004"
  @thread "0197a000-0000-7000-8000-000000000006"
  @path "/instances/annex/schedules/commands/" <> @command

  defp page(run, fields \\ %{}) do
    at = DateTime.utc_now()

    run =
      Map.merge(
        %{
          id: @run,
          trigger: "scheduled",
          name: "Nightly tests",
          script: "make test",
          folder: "app",
          environment: "CI",
          time_limit_minutes: 10,
          pid: 7,
          started_at: at,
          inserted_at: at
        },
        run
      )

    ended = %{id: @old, outcome: "ok", started_at: at, finished_at: at, inserted_at: at}

    Map.merge(
      %{
        routine: %{
          id: @command,
          name: "Nightly tests",
          domain: "work",
          cron: "47 4 * * *",
          enabled: true,
          next_run_at: DateTime.add(at, 3600),
          inserted_at: at,
          script: "make test",
          folder: "app",
          environment: "CI",
          time_limit_minutes: 10
        },
        run: run,
        runs: [Map.take(run, [:id, :pid, :started_at, :inserted_at, :finished_at]), ended],
        people: [],
        log: %{text: "one\ntwo", more: true, cut: false, bytes: 8, at: at}
      },
      fields
    )
  end

  defp annex!(page, opts \\ []) do
    test = self()
    capabilities = Keyword.get(opts, :capabilities, %{"schedule_details" => true})
    {:ok, answer} = Agent.start_link(fn -> page end)

    FleetStub.online!("annex", %{"capabilities" => capabilities}, fn
      %{method: "GET", request_path: "/peer/v1/operator/schedules/commands/" <> _} = conn ->
        send(test, {:asked, Plug.Conn.fetch_query_params(conn).query_params})

        case Agent.get(answer, & &1) do
          %{} = page -> Req.Test.json(conn, page)
          status when is_integer(status) -> Plug.Conn.send_resp(conn, status, "")
          why -> conn |> Plug.Conn.put_status(422) |> Req.Test.json(%{error: why})
        end

      %{method: "GET", request_path: "/peer/v1/operator/schedules/choices"} = conn ->
        Req.Test.json(conn, %{
          agents: [],
          default: nil,
          why_not: opts[:why_not],
          both_domains: false
        })

      %{method: "POST", request_path: "/peer/v1/operator/schedules"} = conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)
        send(test, {:tapped, Jason.decode!(body)})
        {status, body} = Keyword.get(opts, :reply, {200, %{"done" => true}})
        conn |> Plug.Conn.put_status(status) |> Req.Test.json(body)

      conn ->
        Plug.Conn.send_resp(conn, 404, "")
    end)

    answer
  end

  defp open(conn, path \\ @path) do
    {:ok, view, _html} = live(conn, path)
    render_async(view)
    view
  end

  test "the page shows its runs and its log, and its links stay on that machine", %{conn: conn} do
    annex!(
      page(%{
        tell: "sent",
        tell_thread_id: @thread,
        outcome: "ok",
        finished_at: DateTime.utc_now()
      })
    )

    view = open(conn)

    assert has_element?(view, "#command-facts [data-instance=annex]", "annex")
    assert has_element?(view, "#command-log-" <> @run, "two")
    assert has_element?(view, "#command-what-ran", "names only")
    assert has_element?(view, "#command-run-" <> @old <> "[href='#{@path}?run=#{@old}']")
    assert has_element?(view, "#command-run-thread[href='/instances/annex/chat/#{@thread}']")

    # The file is on that machine.
    refute has_element?(view, "#command-log-#{@run}-copy-path")

    view |> element("#command-run-" <> @old) |> render_click()
    render_async(view)
    assert_receive {:asked, %{"run" => @old, "earlier" => "false"}}
  end

  @tag spec: "ontic.web.shell.req.diagnose_thread"
  test "a command that fails there leads to the Operator of that machine", %{conn: conn} do
    at = DateTime.utc_now()

    failed =
      page(%{outcome: "exited", exit_code: 2, finished_at: at, last_line: "2 tests failed"})

    failed = put_in(failed, [:routine, :failing_since], at)
    said = %{"schedule_details" => true, "diagnose" => true, "operator" => "operator"}
    annex!(failed)
    view = open(conn)
    assert has_element?(view, "#command-failing", "Failing since")
    refute has_element?(view, "#command-failing-diagnose")

    Ontic.Fleet.Store.update("annex", &put_in(&1.snapshot["capabilities"], said))
    view = open(conn)

    assert {:error, {:live_redirect, %{to: "/instances/annex/chat/operator?diagnose=" <> _}}} =
             view |> element("#command-failing-diagnose") |> render_click()
  end

  test "a log that grows is read again, and earlier lines are asked for", %{conn: conn} do
    answer = annex!(page(%{}))
    view = open(conn)
    more = %{text: "one\ntwo\nthree", more: false, bytes: 14, at: DateTime.utc_now()}
    Agent.update(answer, &%{&1 | log: more})

    # Its timer, which runs every five seconds while a run goes on.
    send(view.pid, :look)
    render_async(view)
    assert has_element?(view, "#command-log-" <> @run, "three")

    Agent.update(answer, &put_in(&1, [:log, :more], true))
    send(view.pid, :look)
    render_async(view)
    render_click(view, "earlier")
    assert_receive {:asked, %{"earlier" => "true"}}
    render_async(view)
  end

  test "Stop, the switch and Run now go there, and a refusal is said", %{conn: conn} do
    answer = annex!(page(%{}))
    view = open(conn)
    view |> element("#command-stop") |> render_click()
    assert_receive {:tapped, %{"action" => "stop", "run" => @run, "id" => @command}}
    render_async(view)
    view |> element("#command-switch") |> render_click()
    assert_receive {:tapped, %{"action" => "off", "kind" => "command"}}
    render_async(view)

    ended = page(%{outcome: "ok", finished_at: DateTime.utc_now()})
    Agent.update(answer, fn _was -> ended end)
    send(view.pid, :look)
    render_async(view)
    view |> element("#command-run-now") |> render_click()
    assert_receive {:tapped, %{"action" => "run"}}
    render_async(view)
    assert has_element?(view, "#command-toast", "Started on annex.")
  end

  test "what that machine refuses stands in the toast", %{conn: conn} do
    annex!(page(%{}), reply: {422, %{"error" => "That is not there any more."}})
    view = open(conn)
    view |> element("#command-stop") |> render_click()
    assert_receive {:tapped, _stop}
    render_async(view)
    assert has_element?(view, "#command-toast", "That is not there any more.")
  end

  test "one that is gone there leaves the page, and a machine that only fails keeps it", ctx do
    answer = annex!(page(%{}))
    view = open(ctx.conn)
    Agent.update(answer, fn _page -> 500 end)
    send(view.pid, :look)
    render_async(view)
    assert has_element?(view, "#command-note")
    assert has_element?(view, "#command-log-" <> @run, "two")

    # Also what a link hears whose access ended.
    Agent.update(answer, fn _page -> "That is not there any more." end)
    send(view.pid, :look)
    render_async(view)
    assert has_element?(view, "#command-note", "That is not there any more.")
    refute has_element?(view, "[id^=command-log-]")
    refute render(view) =~ "make test"
  end

  test "one of a domain the link does not serve here stays out", %{conn: conn} do
    annex!(page(%{}, %{routine: %{page(%{}).routine | domain: "personal"}}))
    view = open(conn)
    refute render(view) =~ "Nightly tests"
  end

  test "an older Ontic there and one out of reach say so", %{conn: conn} do
    annex!(page(%{}), capabilities: %{"schedules" => true})
    FleetStub.older!("annex")
    assert conn |> open() |> has_element?("#command-note", "annex runs an older Ontic")

    path = "/instances/nowhere/schedules/commands/" <> @command
    assert conn |> open(path) |> has_element?("#command-note", "nowhere is out of reach")
  end

  describe "Edit" do
    @describetag spec: "ontic.web.shell.req.linked_schedule_edits"
    @edits %{"schedule_details" => true, "schedule_edits" => true}

    test "sends only what changed, and says that values stay there", %{conn: conn} do
      saved = %{"id" => @command, "name" => "Nightly tests", "enabled" => true}
      annex!(page(%{}), capabilities: @edits, reply: {200, %{"saved" => saved}})
      view = open(conn)
      view |> element("#command-edit") |> render_click()
      render_async(view)
      assert has_element?(view, "#command-there", "It runs on annex")
      assert has_element?(view, "#command-environment-there", "Values stay on annex")
      refute has_element?(view, "#command-test-run")

      # A known name alone is fine. The folder crossed as its name and stays as it is.
      fields = %{"script" => "make all", "environment" => "CI\nNEW=3"}
      view |> element("#command-form") |> render_change(%{"command" => fields})
      refute has_element?(view, "#command-form", "NAME=value on line")
      view |> element("#command-form") |> render_submit(%{"command" => fields})

      assert_receive {:tapped,
                      %{"action" => "save", "kind" => "command", "id" => @command} = sent}

      assert sent["attrs"] == fields
      render_async(view)
      assert has_element?(view, "#command-toast", "On annex: Saved.")
    end

    test "Delete goes there and can be undone", %{conn: conn} do
      annex!(page(%{}), capabilities: @edits)
      view = open(conn)
      view |> element("#command-edit") |> render_click()
      render_async(view)
      view |> element("#command-delete") |> render_click()
      assert_receive {:tapped, %{"action" => "delete", "id" => @command}}
      render_async(view)
      assert has_element?(view, "#command-toast", "Deleted Nightly tests on annex.")
      render_click(view, "undo_delete_there", %{})
      assert_receive {:tapped, %{"action" => "restore"}}
      render_async(view)
    end

    test "a link that may start no work there says so in place of the form", %{conn: conn} do
      why = "annex lets homebox start no work there."
      annex!(page(%{}), capabilities: @edits, why_not: why)
      view = open(conn)
      view |> element("#command-edit") |> render_click()
      render_async(view)
      assert has_element?(view, "#command-toast", why)
      refute has_element?(view, "#command-form")
    end
  end
end
