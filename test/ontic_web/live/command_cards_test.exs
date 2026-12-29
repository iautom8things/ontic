defmodule OnticWeb.CommandCardsTest do
  # A command's approval card in the four places that show one, the reason an
  # approval fails, and the rows of command routines on Home.
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Ontic.{Agents, CommandRoutines, FakeHarness, Holds, Ledger, Projects, Repo}
  alias Ontic.Attention.Row
  alias Ontic.CommandRoutines.{Routine, Run}
  alias Ontic.Holds.Hold
  alias OnticWeb.Components.ThreadTrustComponents
  alias OnticWeb.ObjectComponents

  @script Enum.map_join(1..40, "\n", &"echo step #{&1}")

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)

    u = System.unique_integer([:positive])
    pm = Agents.current_version(Agents.get("triage-pm"))

    {:ok, project} =
      Projects.create(:owner, %{name: "Command #{u}", slug: "command-#{u}", domain: :work})

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "command-#{u}",
        name: "Command #{u} PM",
        kind: :chat,
        project_id: project.id,
        harness: pm.harness,
        model: pm.model,
        profile: pm.profile,
        permission: pm.permission,
        tools: pm.tools
      })

    %{agent: agent, session: Ontic.ToolsHelpers.session!(agent, %{project_id: project.id})}
  end

  defp command(agent) do
    %{
      "runs" => "command",
      "name" => "Nightly tests",
      "script" => @script,
      "folder" => "~/dev/app",
      "environment" => "CI=1",
      "cron" => "47 4 * * *",
      "cadence" => "Daily at 04:47",
      "time_limit_minutes" => 240,
      "retries" => 0,
      "retry_minutes" => 5,
      "agent_id" => agent.id,
      "agent_slug" => agent.slug,
      "agent_name" => agent.name,
      "instruction" => "Fix it if it is ours.",
      "delivery" => "own_thread",
      "domain" => "work"
    }
  end

  defp prompt(agent, fields) do
    Map.merge(
      %{
        "name" => "Morning brief",
        "prompt" => "Check the board.",
        "cron" => "0 9 * * *",
        "cadence" => "Daily at 09:00",
        "agent_id" => agent.id,
        "agent_name" => agent.name
      },
      fields
    )
  end

  defp proposal!(session, payload) do
    {:ok, {_change, hold}} =
      Ledger.transact({:system, :test}, "Insert a proposal", fn _change ->
        Repo.advisory_lock!("holds")
        n = Repo.one(from h in Hold, select: coalesce(max(h.n), 0)) + 1

        {:ok,
         Repo.insert!(%Hold{
           n: n,
           ref: Hold.ref(n),
           kind: :routine_proposal,
           agent_id: session.agent_id,
           session_id: session.id,
           project_id: session.project_id,
           target: payload["name"],
           tool: "routines.propose",
           payload: payload
         })}
      end)

    hold
  end

  defp home(conn) do
    {:ok, view, _html} = live(conn, ~p"/")
    render_async(view)
    view
  end

  # All of the script, and the three answers on the event its place listens to.
  defp assert_card(has?, id, event, target) do
    assert has?.("##{id}", "echo step 1")
    assert has?.("##{id}", "echo step 40")

    assert has?.("##{id}-dismiss[phx-click=#{event.deny}][#{target}]", "Dismiss")

    assert has?.(
             "##{id}-approve[phx-click=#{event.approve}][#{target}]:not([phx-value-run])",
             "Approve"
           )

    assert has?.(
             "##{id}-run[phx-click=#{event.approve}][#{target}][phx-value-run=now]",
             "Approve and run now"
           )
  end

  @thread_events %{approve: "approve_hold", deny: "deny_hold"}

  describe "the approval card" do
    @tag spec: "ontic.command_routines.req.approval"
    test "waits on Home open, whole and with no one-tap Approve on its folded row", %{
      conn: conn,
      agent: agent,
      session: session
    } do
      hold = proposal!(session, command(agent))
      asked = proposal!(session, prompt(agent, %{}))
      view = home(conn)

      row = "routine-prop-" <> hold.ref
      events = %{approve: "att_approve", deny: "att_deny"}

      assert_card(
        &has_element?(view, &1, &2),
        "object-#{row}-command",
        events,
        "phx-value-row=#{row}"
      )

      view |> element("#object-#{row}-toggle", "Nightly tests") |> render_click()
      refute has_element?(view, "#object-#{row}")
      assert has_element?(view, "#waiting-row-#{row}-open", "Nightly tests")
      refute has_element?(view, "#waiting-row-#{row} [phx-click=att_approve]")
      assert has_element?(view, "#waiting-row-routine-prop-#{asked.ref}-approve", "Approve")

      view |> element("#waiting-row-#{row}-open") |> render_click()
      view |> element("#object-#{row}-command-dismiss") |> render_click()
      assert Holds.get(hold.id).status == :denied
      refute has_element?(view, "#waiting-row-#{row}")
    end

    @tag spec: "ontic.command_routines.req.approval"
    test "stands whole in the thread and in its Ledger", %{
      conn: conn,
      agent: agent,
      session: session
    } do
      hold = proposal!(session, command(agent))
      {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)
      render_async(view)

      view |> element("#ledger-attention") |> render_click()
      render_async(view)
      id = "ledger-command-" <> hold.id
      assert_card(&has_element?(view, &1, &2), id, @thread_events, "phx-value-id='#{hold.id}'")
      refute has_element?(view, "#ledger-rp-approve-" <> hold.id)

      view |> element("##{id}-dismiss") |> render_click()
      assert Holds.get(hold.id).status == :denied

      html =
        render_component(&ObjectComponents.object/1, %{
          entry: %{type: :hold, hold: hold},
          thread: %{name: agent.name}
        })

      assert_card(
        &html_has?(html, &1, &2),
        "routine-proposal-#{hold.ref}-command",
        @thread_events,
        "phx-value-id='#{hold.id}'"
      )
    end

    @tag spec: "ontic.command_routines.req.approval"
    test "stands whole in Review and on a worker's card", %{agent: agent, session: session} do
      hold = proposal!(session, command(agent))

      worker = %{
        pending_holds: [hold],
        worker: %Ontic.Workers.Worker{ticket_ref: "app-1", title: "Tidy", session_id: session.id}
      }

      for {html, id} <- [
            {render_component(&ThreadTrustComponents.delegations_bar/1, %{
               workers: [worker],
               hold_workers: %{
                 session.id => %{
                   ref: "app-1",
                   title: "Tidy",
                   mark: :template,
                   path: "/chat/app-1"
                 }
               },
               collapsed: false
             }), "delegation-hold-command-" <> hold.id},
            {render_component(&ThreadTrustComponents.inline_hold_strip/1, %{
               id: "strip",
               holds: [hold]
             }), "strip-command-" <> hold.id}
          ] do
        assert_card(
          &html_has?(html, &1, &2),
          id,
          @thread_events,
          "phx-value-id='#{hold.id}'"
        )

        refute html_has?(html, "[id$='-approve-#{hold.id}']", "")
      end
    end

    @tag spec: "ontic.command_routines.req.approval"
    test "Approve and run now makes the routine and one run of it, asked for by the proposer", %{
      conn: conn,
      agent: agent,
      session: session
    } do
      hold = proposal!(session, command(agent))
      view = home(conn)
      row = "routine-prop-" <> hold.ref

      view |> element("#object-#{row}-command-run", "Approve and run now") |> render_click()
      render_async(view)

      assert %{status: :approved, payload: %{"routine_id" => id}} = Holds.get(hold.id)
      assert %Routine{script: @script, enabled: true} = CommandRoutines.get(id)

      assert [%Run{trigger: "agent", script: @script, finished_at: nil} = run] =
               CommandRoutines.runs(id)

      assert {run.asked_by_agent_id, run.asked_by_session_id} == {agent.id, session.id}
      refute has_element?(view, "#waiting-row-#{row}")
    end

    @tag spec: "ontic.command_routines.req.approval"
    test "Approve and run now asks Holds to run it, and Approve does not" do
      assert ObjectComponents.approval_opts(%{"id" => "h", "run" => "now"}) == [run_now: true]
      assert ObjectComponents.approval_opts(%{"id" => "h"}) == []
      assert ObjectComponents.approval_opts(%{"id" => "h", "run" => "later"}) == []
    end
  end

  describe "an approval that fails" do
    test "says why in the thread and on Home", %{conn: conn, agent: agent, session: session} do
      hold = proposal!(session, prompt(agent, %{"cron" => "whenever"}))
      why = "Could not approve. That schedule does not read as"

      view = home(conn)
      view |> element("#waiting-row-routine-prop-#{hold.ref}-approve") |> render_click()
      assert render(view) =~ why

      {:ok, thread, _html} = live(conn, "/chat/" <> agent.slug)
      render_async(thread)
      assert render_click(thread, "approve_hold", %{"id" => hold.id}) =~ why
      assert Holds.get(hold.id).status == :pending
    end

    test "gives the first error in words, a refusal as it is, and else asks for another try" do
      changeset =
        {%{}, %{name: :string, folder: :string}}
        |> Ecto.Changeset.change()
        |> Ecto.Changeset.add_error(:name, "Keep the name under %{count} characters.", count: 120)
        |> Ecto.Changeset.add_error(:folder, "can't be blank")

      assert ObjectComponents.approval_failed(changeset) ==
               "Could not approve. Keep the name under 120 characters."

      blank = %{changeset | errors: [folder: {"can't be blank", []}]}

      assert ObjectComponents.approval_failed(blank) ==
               "Could not approve. Folder can't be blank."

      assert ObjectComponents.approval_failed({:refused, "It can't run here."}) ==
               "Could not approve. It can't run here."

      assert ObjectComponents.approval_failed(:lost) == "Could not approve. Try again."
    end
  end

  describe "command routines on Home" do
    defp routine!(fields) do
      %Routine{name: "Nightly tests", script: "make test", domain: :work, cron: "47 4 * * *"}
      |> struct!(fields)
      |> Repo.insert!()
    end

    defp run!(routine, fields) do
      now = DateTime.utc_now()

      %Run{
        routine_id: routine.id,
        trigger: "scheduled",
        name: routine.name,
        script: routine.script,
        folder: "~",
        time_limit_minutes: 240,
        started_at: DateTime.add(now, -33 * 60 - 60),
        finished_at: DateTime.add(now, -60),
        outcome: "ok"
      }
      |> struct!(fields)
      |> Repo.insert!()
    end

    @tag spec: "ontic.command_routines.req.home"
    @tag spec: "ontic.attention.command_rows"
    test "a failure offers Run now folded, and its log, Diagnose and Dismiss open", %{
      conn: conn,
      agent: agent
    } do
      since = DateTime.add(DateTime.utc_now(), -2 * 86_400)

      routine =
        routine!(
          agent_id: agent.id,
          project_id: agent.project_id,
          failing_since: since,
          failed_runs: 3,
          failure_told_at: since
        )

      run =
        run!(routine,
          outcome: "failed",
          exit_code: 1,
          reason: "Exit code 1.",
          last_line: "make: *** [test] Error 1"
        )

      view = home(conn)
      row = "command-fail-#{routine.id}-#{DateTime.to_unix(since)}"
      assert has_element?(view, "#waiting-row-#{row}-open", "Nightly tests failed")
      assert has_element?(view, "#waiting-row-#{row}-retry[phx-click=att_retry]", "Run now")

      view |> element("#waiting-row-#{row}-open") |> render_click()
      object = "#object-" <> row
      assert has_element?(view, object <> "-failure", "Exit code 1 after 33 min.")
      assert has_element?(view, object <> "-failure", "3 runs in a row since")
      assert has_element?(view, object <> "-line", "make: *** [test] Error 1")
      assert has_element?(view, object <> "-told", "#{agent.name} was told on")
      assert has_element?(view, object <> "-log[href='#{Run.path(run)}']", "Open the log")
      assert has_element?(view, object <> "-run[phx-click=att_retry]", "Run now")
      assert has_element?(view, object <> "-failure-diagnose", "Ask Operator")
      refute has_element?(view, object <> "-send")

      assert view |> element(object <> "-dismiss", "Dismiss") |> render_click() =~
               "It comes back if it still fails in 6 days."

      render_async(view)
      refute has_element?(view, "#waiting-row-#{row}")
      refute has_element?(home(conn), "#waiting-row-#{row}")
    end

    @tag spec: "ontic.command_routines.req.home"
    test "a routine that never ran says so and opens its page", %{conn: conn} do
      since = DateTime.add(DateTime.utc_now(), -86_400)

      routine =
        routine!(
          failing_since: since,
          failed_runs: 1,
          missed_runs: 4,
          last_success_at: DateTime.add(since, -5 * 86_400)
        )

      view = home(conn)
      row = "command-fail-#{routine.id}-#{DateTime.to_unix(since)}"
      view |> element("#waiting-row-#{row}-open", "Nightly tests has not run") |> render_click()

      object = "#object-" <> row

      assert has_element?(
               view,
               object <> "-failure",
               "It missed its last 4 slots. Last good run on"
             )

      assert has_element?(view, object <> "-log[href='#{Routine.path(routine)}']", "Open routine")
      refute has_element?(view, object <> "-told")
    end

    @tag spec: "ontic.command_routines.req.home"
    @tag spec: "ontic.attention.command_rows"
    test "a result shows its text, 12 lines first, and is put away with one tap", %{conn: conn} do
      routine = routine!([])
      older = run!(routine, tell: "home", tell_kind: "result", result: "2 suites failed")
      text = "3 suites failed\n" <> Enum.map_join(1..20, "\n", &"suite #{&1} of 20")
      run = run!(routine, tell: "home", tell_kind: "result", result: text)

      view = home(conn)
      row = "command-result-" <> run.id
      assert has_element?(view, "#waiting-row-#{row}-dismiss[phx-click=att_deny]", "Dismiss")
      view |> element("#waiting-row-#{row}-open", "3 suites failed") |> render_click()

      object = "#object-" <> row
      assert has_element?(view, object <> "-from", "Nightly tests · ")
      assert has_element?(view, object <> "-text", "suite 12 of 20")
      assert has_element?(view, object <> "-text-rest.hidden", "suite 13 of 20")
      refute has_element?(view, object <> "-text-rest", "suite 12 of 20")
      assert has_element?(view, object <> "-text-all", "Show all")
      assert has_element?(view, object <> "-open[href='#{Run.path(run)}']", "Open run")
      refute has_element?(view, object <> "-send")

      assert view |> element(object <> "-dismiss") |> render_click() =~ "Dismissed."
      render_async(view)
      refute has_element?(view, "#waiting-row-#{row}")
      refute has_element?(home(conn), "[id^=waiting-row-command-result-]")
      # The one it stood for is put away too, so no page looks for it again.
      assert Repo.reload!(older).seen_at != nil
    end

    @tag spec: "ontic.command_routines.req.home"
    test "a result that did not reach its agent says why and offers Send again", %{
      conn: conn,
      agent: agent
    } do
      routine = routine!(agent_id: agent.id)

      run =
        run!(routine,
          tell: "failed",
          tell_kind: "recovery",
          tell_note: "It works again. It failed 3 times.",
          tell_error: "Its chat is archived."
        )

      view = home(conn)
      row = "command-result-" <> run.id
      view |> element("#waiting-row-#{row}-open", "Nightly tests finished") |> render_click()

      object = "#object-" <> row
      assert has_element?(view, object, "It works again. It failed 3 times.")

      assert has_element?(
               view,
               object <> "-told",
               "It did not reach #{agent.name}. Its chat is archived."
             )

      assert has_element?(view, object <> "-send[phx-click=att_send_again]", "Send again")
    end

    test "a failure's text and its lost message stand in its one row" do
      now = DateTime.utc_now()
      run = %Run{id: Ecto.UUID.generate(), routine_id: Ecto.UUID.generate(), finished_at: now}

      routine = %Routine{
        id: run.routine_id,
        name: "Nightly tests",
        failing_since: now,
        failed_runs: 1,
        failure_told_at: now
      }

      failed = %{
        run
        | outcome: "failed",
          reason: "The disk is full, so it could not start.",
          result: "a, b, c",
          tell: "failed",
          tell_error: "Its chat is archived."
      }

      html =
        render_component(&ObjectComponents.home_object/1, %{
          row: %Row{
            id: "command-fail-1",
            group: :retry,
            kind: :failed_command,
            source: :ontic,
            title: "Nightly tests failed",
            action: :retry,
            who: %{tile: :command},
            data: %{
              routine: routine,
              run: failed,
              said: failed,
              agent: "Triage PM",
              reader: "Triage PM"
            }
          },
          now: now
        })

      object = "#object-command-fail-1"
      assert html_has?(html, object <> "-failure", "The disk is full, so it could not start.")
      refute html =~ "in a row"
      assert html_has?(html, object <> "-text", "a, b, c")
      assert html_has?(html, object <> "-told", "It did not reach Triage PM.")
      refute html =~ "was told"
      assert html_has?(html, object <> "-send", "Send again")
    end
  end

  defp html_has?(html, selector, text) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.any?(&(LazyHTML.text(&1) =~ text))
  end
end
