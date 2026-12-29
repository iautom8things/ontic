defmodule OnticWeb.Live.ThreadCockpitTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Agents, FakeHarness, Flows, Projects, Repo, Runtime, Threads}
  alias Ontic.Holds.Hold
  alias Ontic.Sessions.Session
  alias Ontic.Workers.{Server, Worker}
  alias OnticWeb.Components.WorkerPeekDrawer
  alias OnticWeb.ThreadGuard

  setup :register_and_log_in_owner

  setup do
    owner = self()
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    FakeHarness.setup()
    on_exit(fn -> Ontic.DataCase.stop_sessions_for(owner) end)
    :ok
  end

  defp project_and_pm!(opts \\ []) do
    u = System.unique_integer([:positive])
    pm = Agents.current_version(Agents.get("triage-pm"))

    {:ok, project} =
      Projects.create(:owner, %{
        name: "Cockpit #{u}",
        slug: "cockpit-#{u}",
        domain: :work,
        autonomy: Keyword.get(opts, :project_autonomy, %{})
      })

    {:ok, %{agent: agent}} =
      Agents.create(:owner, %{
        slug: "cockpit-#{u}",
        name: "Cockpit #{u} PM",
        kind: :chat,
        project_id: project.id,
        harness: pm.harness,
        model: pm.model,
        profile: pm.profile,
        permission: Keyword.get(opts, :permission, :ask),
        tools: pm.tools,
        autonomy: Keyword.get(opts, :agent_autonomy, %{})
      })

    {:ok, project} = Projects.update(:owner, project, %{lead_agent_id: agent.id})
    {project, agent}
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "clickable #thread-autonomy-pill renders eagerly on thread open and jumps straight to Inspector Context",
       %{conn: conn} do
    {project, agent} =
      project_and_pm!(
        permission: :run_free,
        project_autonomy: %{
          "slack_reply" => true,
          "jira_comment" => true,
          "cross_domain" => true
        }
      )

    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)

    assert has_element?(view, "#thread-autonomy-pill", "Run free · Slack replies (+2)")
    refute has_element?(view, "#inspector-context")

    view |> element("#thread-autonomy-pill") |> render_click()
    render_async(view)

    assert has_element?(view, "#thread-inspector[data-state=open]")
    assert has_element?(view, "#inspector-context")
    assert has_element?(view, "#context-autonomy-grants", "Slack replies")
    assert has_element?(view, "#context-autonomy-grants", "Jira comments")
    assert has_element?(view, "#context-autonomy-grants", "Cross-domain")
    # The phone header has no room for the pill, so Context reads it first there.
    assert has_element?(
             view,
             "#context-thread-status #context-autonomy-pill",
             "Run free · Slack replies (+2)"
           )

    # Guarded default pill when no grants and Ask first permission.
    {_p2, guarded_agent} = project_and_pm!(permission: :ask)
    {:ok, guarded_view, _html} = live(conn, "/chat/" <> guarded_agent.slug)
    assert has_element?(guarded_view, "#thread-autonomy-pill", "Guarded · Ask first")

    # Run free with no external write grants reads "Run free · Drafts" and Inspector Context reads External writes / Drafts only.
    {_p3, run_free_agent} = project_and_pm!(permission: :run_free)
    {:ok, rf_view, _html} = live(conn, "/chat/" <> run_free_agent.slug)
    assert has_element?(rf_view, "#thread-autonomy-pill", "Run free · Drafts")
    rf_view |> element("#thread-autonomy-pill") |> render_click()
    render_async(rf_view)
    assert has_element?(rf_view, "#context-autonomy", "External writes")
    assert has_element?(rf_view, "#context-autonomy-ask", "Drafts only")

    # Direct ThreadGuard.autonomy_pill/2 coverage across modes and grants.
    assert ThreadGuard.autonomy_pill(%{}, :ask).label == "Guarded · Ask first"
    assert ThreadGuard.autonomy_pill(%{}, :run_free).label == "Run free · Drafts"

    assert ThreadGuard.autonomy_pill(%{"slack_reply" => true, "jira_comment" => true}, :run_free).label ==
             "Run free · Slack replies (+1)"

    assert ThreadGuard.thread_flows(nil) == []
    _ = project
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "Inspector's stand-in shows on the phone's tap before the server renders Inspector",
       %{conn: conn} do
    {_project, agent} = project_and_pm!()
    {:ok, view, html} = live(conn, "/chat/" <> agent.slug)

    # The stand-in waits closed, phone only, and the tap names it as the
    # loading target, so it slides up before the reply.
    assert has_element?(view, "#thread-inspector-opening[data-state=closed][data-preopen]")
    assert has_element?(view, "#thread-inspector-opening #inspector-opening-loading", "Loading")
    refute has_element?(view, "#inspector-opening-tabs [aria-checked=true]")
    refute has_element?(view, "#thread-inspector")

    [toggle] =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("#inspector-toggle")
      |> LazyHTML.attribute("phx-click")

    assert [["push", %{"event" => "toggle_inspector", "loading" => "#thread-inspector-opening"}]] =
             Jason.decode!(toggle)

    # Inspector takes the stand-in's place, its tabs heading the sheet.
    view |> element("#inspector-toggle") |> render_click()
    render_async(view)

    assert has_element?(
             view,
             "#thread-inspector[data-state=open][data-stand-in=thread-inspector-opening]"
           )

    assert has_element?(view, "#inspector-tabs-evidence[aria-checked=true]", "Activity")

    assert has_element?(
             view,
             "div[class*='max-desk:not-focus-within:sr-only'] > #inspector-title"
           )

    view |> element("#inspector-close") |> render_click()
    refute has_element?(view, "#thread-inspector")
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "Activity counts live flows and opens Inspector Work for cancellation",
       %{conn: conn} do
    {project, _agent} = project_and_pm!()
    {:ok, thread} = Threads.create(project, %{title: "Flow cockpit"}, by: :owner)

    {:ok, view, _html} = live(conn, "/chat/" <> thread.id)
    # Hidden when zero active items exist.
    refute has_element?(view, "#delegations-bar")

    # Start a fan-out/join flow -> PubSub updates the open PM thread live!
    {:ok, run} =
      Flows.start_run(%{
        title: "Verify deploy matrix",
        mode: :fan_out_join,
        domain: :work,
        project_id: project.id,
        parent_thread_id: thread.id,
        steps: [
          %{name: "lint", role: "checker", harness: "claude", stage_index: 0, prompt: "Lint"},
          %{name: "bench", role: "perf", harness: "codex", stage_index: 0, prompt: "Bench"},
          %{name: "summary", role: "lead", stage_index: 1, prompt: "Summarize"}
        ]
      })

    assert eventually(fn -> has_element?(view, "#inspector-toggle", "1") end, 5_000)
    refute has_element?(view, "#delegations-bar")
    refute has_element?(view, "#thread-ledger-bar")
    view |> element("#inspector-toggle") |> render_click()
    render_async(view)
    assert has_element?(view, "#inspector-work")
    assert has_element?(view, "#inspector-flows")
    assert has_element?(view, "#insp-flow-pipeline-#{run.id}", "Verify deploy matrix")
    assert has_element?(view, "#insp-flow-pipeline-#{run.id}", "Stage 1 · Fan-out (2)")
    assert has_element?(view, "#insp-flow-pipeline-#{run.id}", "Stage 2 · Join")

    # A running step's tools show here as they come.
    step = Enum.find(run.steps, &(&1.name == "lint"))
    session_id = Ecto.UUID.generate()

    step
    |> Ecto.Changeset.change(status: :running, session_id: session_id)
    |> Ontic.Repo.update!()

    {:ok, _} = Registry.register(Ontic.Flows.Live, session_id, %{tool: "Bash", tools: 2})
    Phoenix.PubSub.broadcast(Ontic.PubSub, Flows.topic(), {:flow_changed, run.id})
    row = "#insp-flow-pipeline-#{run.id} [data-flow-step=lint] [data-flow-activity]"
    assert eventually(fn -> has_element?(view, row, "Running a command · 2 tools") end, 5_000)

    Registry.update_value(Ontic.Flows.Live, session_id, &%{&1 | tools: 3})
    Phoenix.PubSub.broadcast(Ontic.PubSub, Flows.live_topic(), {:flow_activity, run.id})
    assert eventually(fn -> has_element?(view, row, "3 tools") end, 5_000)

    # A redraw for another reason keeps to the page's last read, which is at most one a second.
    Registry.update_value(Ontic.Flows.Live, session_id, &%{&1 | tools: 99})
    activity = %{session_id => %{tool: "Bash", tools: 3}}

    html =
      render_component(&OnticWeb.Components.ThreadTrustComponents.inspector_work/1,
        flows: [Flows.get_run(run.id)],
        flow_activity: activity
      )

    assert html =~ "3 tools"
    refute html =~ "99 tools"

    # 1-click Cancel flow cancels in Postgres and hides the active strip.
    view |> element("#insp-flow-pipeline-#{run.id}-cancel") |> render_click()
    assert Flows.get_run(run.id).status == :cancelled
    refute has_element?(view, "#delegation-flow-#{run.id}")
    assert has_element?(view, "#insp-flow-pipeline-#{run.id}[data-flow-status=cancelled]")
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "1-click Peek opens 360px WorkerPeekDrawer with live session ring streaming, pending hold unblock, and zero shift",
       %{conn: conn} do
    {project, agent} = project_and_pm!()
    u = System.unique_integer([:positive])
    ref = "peek-#{u}"
    worker_agent = Agents.get("worker")

    {:ok, sid} =
      Runtime.start_session(worker_agent,
        kind: :worker,
        ticket_ref: ref,
        worktree: System.tmp_dir!(),
        project: project
      )

    :ok =
      Runtime.send_system(
        sid,
        "!tool Edit lib/demo.ex\n!reply Running checks now.\n!hang",
        "test"
      )

    assert eventually(
             fn ->
               case Runtime.info(sid) do
                 %{status: :running, ring: ring} when is_list(ring) ->
                   Enum.any?(ring, &match?(%{event: {:message_done, _}}, &1))

                 _ ->
                   false
               end
             end,
             5_000
           )

    {:ok, {_change, hold}} =
      Ontic.Ledger.transact({:system, :test}, "Insert peek worker and hold", fn _ ->
        import Ecto.Query
        Repo.advisory_lock!("holds")
        base_n = Repo.one(from h in Hold, select: coalesce(max(h.n), 0))

        Repo.insert!(%Worker{
          ticket_ref: ref,
          title: "Fix webhook retry",
          board: "cockpit",
          repo: "/tmp/cockpit",
          domain: :work,
          harness: :claude,
          status: :started,
          stage: :working,
          project_id: project.id,
          started_by_agent_id: agent.id,
          session_id: sid,
          session_ids: [sid]
        })

        h =
          Repo.insert!(%Hold{
            n: base_n + 1,
            ref: Hold.ref(base_n + 1),
            kind: :tool,
            class: :remote_delete,
            status: :pending,
            agent_id: worker_agent.id,
            session_id: sid,
            project_id: project.id,
            target: "gh release delete v1",
            tool: "Bash",
            digest: "peek-hold-#{base_n + 1}",
            payload: %{"command" => "gh release delete v1", "cwd" => "/tmp/cockpit"}
          })

        {:ok, h}
      end)

    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)
    render_async(view)

    view |> element("#inspector-toggle") |> render_click()
    render_async(view)
    # On the phone Inspector is a sheet at 64 percent that drags to 92.
    assert has_element?(view, "#thread-inspector[data-state=open][data-detents='medium large']")
    refute has_element?(view, "#insp-worker-card-#{ref}")
    view |> element("#insp-worker-#{ref}") |> render_click()
    # The worker pushes inside the sheet, and on the phone its Back takes the tabs' place.
    assert has_element?(
             view,
             "#inspector-back-row[data-sheet-step] #inspector-back[data-sheet-back]",
             "Activity"
           )

    assert has_element?(view, "#insp-worker-card-#{ref}-stop:not([data-confirm])")
    refute has_element?(view, "#insp-worker-card-#{ref}-track")
    assert has_element?(view, "#insp-worker-card-#{ref}-peek", "Peek")

    # Click Peek -> opens 360px overlay drawer with track, live tool calls, prose tail, and pending hold!
    view |> element("#insp-worker-card-#{ref}-peek") |> render_click()

    assert has_element?(view, "#worker-peek-drawer")
    assert has_element?(view, "#worker-peek-title", "Fix webhook retry")
    # Opened over Inspector, Peek pushes inside it on the phone: Back returns
    # to the worker, Close closes both, and no second scrim darkens the page.
    assert has_element?(view, "#worker-peek-back-row #worker-peek-back", "Back")
    assert has_element?(view, "#worker-peek-close-all")
    assert has_element?(view, "#worker-peek-drawer-scrim[class*='max-desk:hidden']")
    assert has_element?(view, "#worker-peek-drawer[data-stacked][data-detents='medium large']")
    refute has_element?(view, "#worker-peek-track-#{ref}[data-compact=true]")
    assert has_element?(view, "#worker-peek-calls", "lib/demo.ex")
    assert has_element?(view, "#worker-peek-prose-text", "Running checks now.")
    assert has_element?(view, "#worker-peek-holds-#{ref}-hold-#{hold.id}")
    assert has_element?(view, "#worker-peek-open-thread[href='/chat/#{ref}']", "Open full thread")
    assert has_element?(view, "#worker-peek-stop", "Stop")

    # Ensure 360px drawer container has grid-cols-1 min-w-0 and #thread-col never carries min-h-full.
    doc = view |> render() |> LazyHTML.from_fragment()
    [body_class] = doc |> LazyHTML.query("#worker-peek-body") |> LazyHTML.attribute("class")
    assert body_class =~ "grid-cols-1"
    assert body_class =~ "min-w-0"

    [col_class] = doc |> LazyHTML.query("#thread-cols #thread-col") |> LazyHTML.attribute("class")
    refute col_class =~ "min-h-full"

    # Live session event broadcasts update the open drawer in real time!
    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Runtime.Session.topic(sid),
      {:session, sid,
       {:event,
        %{
          seq: 999,
          at: DateTime.utc_now(),
          event: {:text_delta, %{message_id: "live-tail", text: " All 12 tests passed."}}
        }}}
    )

    assert eventually(
             fn -> has_element?(view, "#worker-peek-prose-text", "All 12 tests passed.") end,
             5_000
           )

    # Approve the worker's pending hold right inside the Peek drawer.
    view |> element("#worker-peek-holds-#{ref}-approve-#{hold.id}") |> render_click()
    assert Repo.get!(Hold, hold.id).status == :approved
    refute has_element?(view, "#worker-peek-holds-#{ref}-hold-#{hold.id}")

    # Close drawer cleanly, back to the worker inside Inspector, then to Activity.
    view |> element("#worker-peek-close") |> render_click()
    refute has_element?(view, "#worker-peek-drawer")
    assert has_element?(view, "#thread-inspector[data-state=open] #inspector-back-row")
    view |> element("#inspector-back") |> render_click()
    refute has_element?(view, "#inspector-back-row")
    assert has_element?(view, "#insp-worker-#{ref}")

    # Direct WorkerPeekDrawer lifecycle & drawer render check.
    peek = WorkerPeekDrawer.open(ref, instance: "local")
    assert peek.ref == ref
    assert peek.session_id == sid

    peek =
      WorkerPeekDrawer.apply_event(peek, %{
        seq: 1001,
        at: DateTime.utc_now(),
        event: {:text_delta, %{message_id: "unit-tail", text: "Direct stream check."}}
      })

    peek_html =
      render_component(&WorkerPeekDrawer.drawer/1, %{
        peek: Map.put(peek, :stderr, "stderr sample line"),
        now: DateTime.utc_now()
      })

    assert peek_html =~ "Direct stream check."
    assert peek_html =~ "stderr sample line"
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "WorkerPeekDrawer opens cleanly on a live idle worker with ring: [] and Runtime.Session.recent_calls/1 maps",
       %{conn: conn} do
    {project, agent} = project_and_pm!()
    u = System.unique_integer([:positive])
    ref = "idle-peek-#{u}"
    worker_agent = Agents.get("worker")

    {:ok, sid} =
      Runtime.start_session(worker_agent,
        kind: :worker,
        ticket_ref: ref,
        worktree: System.tmp_dir!(),
        project: project
      )

    # Run a complete turn with a tool call so the session transitions back to :idle with ring: []
    # and populated Runtime.Session.recent_calls/1 maps (%{call_id, name, status, args, output}).
    :ok =
      Runtime.send_system(
        sid,
        "!tool Bash git status --short\n!reply Worktree clean.",
        "test"
      )

    assert eventually(
             fn ->
               case Runtime.info(sid) do
                 %{status: :idle, ring: [], recent_calls: [_ | _]} -> true
                 _ -> false
               end
             end,
             5_000
           )

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Insert idle peek worker", fn _ ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: "Check idle peek drawer",
           board: "cockpit",
           repo: "/tmp/cockpit",
           domain: :work,
           harness: :claude,
           status: :started,
           stage: :working,
           project_id: project.id,
           started_by_agent_id: agent.id,
           session_id: sid,
           session_ids: [sid]
         })}
      end)

    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)
    render_async(view)
    view |> element("#inspector-toggle") |> render_click()
    render_async(view)
    refute has_element?(view, "#insp-worker-card-#{ref}")
    view |> element("#insp-worker-#{ref}") |> render_click()
    assert has_element?(view, "#insp-worker-card-#{ref}-stop:not([data-confirm])")
    refute has_element?(view, "#insp-worker-card-#{ref}-track")
    assert has_element?(view, "#insp-worker-card-#{ref}-peek", "Peek")

    # Clicking Peek on the live idle worker must never raise KeyError(:verb) and must render its calls.
    view |> element("#insp-worker-card-#{ref}-peek") |> render_click()
    assert has_element?(view, "#worker-peek-drawer")
    assert has_element?(view, "#worker-peek-title", "Check idle peek drawer")
    %{recent_calls: [%{call_id: call_id} | _]} = Runtime.info(sid)
    assert has_element?(view, "#worker-peek-calls [id='worker-peek-call-#{call_id}']")

    # Direct component check with raw Runtime.Session.recent_calls/1 shape (no :verb or :running keys).
    peek = WorkerPeekDrawer.open(ref, instance: "local")
    assert is_list(peek.calls) and peek.calls != []

    raw_call = %{
      call_id: "call-raw-1",
      name: "Bash",
      status: :completed,
      turn: 1,
      started_at: DateTime.utc_now(),
      ended_at: DateTime.utc_now(),
      args: "mix test --only web_threads",
      output: "12 tests, 0 failures",
      truncated?: false
    }

    html =
      render_component(&WorkerPeekDrawer.drawer/1, %{
        peek: Map.put(peek, :calls, [raw_call]),
        now: DateTime.utc_now()
      })

    assert html =~ "mix test --only web_threads"
    assert html =~ "12 tests, 0 failures"
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "Stop on an idle worker's Activity card ends its session", %{conn: conn} do
    {project, agent} = project_and_pm!()
    ref = "idle-stop-#{System.unique_integer([:positive])}"

    {:ok, sid} =
      Runtime.start_session(Agents.get("worker"),
        kind: :worker,
        ticket_ref: ref,
        worktree: System.tmp_dir!(),
        project: project
      )

    :ok = Runtime.send_system(sid, "!tool Bash git status --short\n!reply Done.", "test")

    assert eventually(
             fn -> match?(%{status: :idle, recent_calls: [_ | _]}, Runtime.info(sid)) end,
             5_000
           )

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Insert idle worker", fn _ ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: "Finished brief",
           repo: "/tmp/cockpit",
           domain: :personal,
           mode: :prompt,
           harness: :claude,
           status: :started,
           stage: :working,
           project_id: project.id,
           started_by_agent_id: agent.id,
           session_id: sid,
           session_ids: [sid]
         })}
      end)

    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)
    render_async(view)
    view |> element("#inspector-toggle") |> render_click()
    render_async(view)
    view |> element("#insp-worker-#{ref}") |> render_click()
    view |> element("#insp-worker-card-#{ref}-stop") |> render_click()

    assert render(view) =~ "Stopped #{ref}."
    assert Repo.get_by!(Worker, ticket_ref: ref).stopped_at
    assert eventually(fn -> Repo.get!(Session, sid).status == :ended end, 5_000)
  end

  @tag spec: ["ontic.web.threads.req.cockpit_flows_and_peek", "ontic.workers.stop"]
  test "Dismiss in Peek marks a crashed worker stopped", %{conn: conn} do
    {project, agent} = project_and_pm!()
    ref = "peek-dismiss-#{System.unique_integer([:positive])}"

    session =
      Ontic.ToolsHelpers.session!(Agents.get("worker"), %{
        kind: :worker,
        ticket_ref: ref,
        project_id: project.id,
        status: :ended,
        end_reason: :crashed,
        ended_at: DateTime.utc_now()
      })

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Insert crashed worker", fn _ ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: "Crashed brief",
           repo: "/tmp/cockpit",
           domain: :personal,
           mode: :prompt,
           harness: :claude,
           status: :started,
           project_id: project.id,
           started_by_agent_id: agent.id,
           session_id: session.id,
           session_ids: [session.id]
         })}
      end)

    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)
    render_async(view)
    view |> element("#inspector-toggle") |> render_click()
    render_async(view)
    render_click(view, "peek_worker", %{"ticket" => ref})
    refute has_element?(view, "#worker-peek-stop")
    view |> element("#worker-peek-dismiss", "Dismiss") |> render_click()

    assert render(view) =~ "Dismissed #{ref}."
    assert Repo.get_by!(Worker, ticket_ref: ref).stopped_at
    refute has_element?(view, "#worker-peek-dismiss")
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "cross-project ad-hoc workers appear on the spawning PM's Activity list",
       %{conn: conn} do
    {_project_a, pm_a} = project_and_pm!()
    {project_b, _pm_b} = project_and_pm!()
    u = System.unique_integer([:positive])
    ref = "xproj-#{u}"

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Insert cross-project worker", fn _ ->
        {:ok,
         Repo.insert!(%Worker{
           ticket_ref: ref,
           title: "Fix quarry build script",
           board: "quarry",
           repo: "/tmp/quarry",
           domain: :work,
           harness: :claude,
           status: :starting,
           stage: :started,
           project_id: project_b.id,
           started_by_agent_id: pm_a.id
         })}
      end)

    {:ok, view, _html} = live(conn, "/chat/" <> pm_a.slug)
    render_async(view)

    refute has_element?(view, "#delegations-bar")
    view |> element("#inspector-toggle") |> render_click()
    render_async(view)
    assert has_element?(view, "#insp-worker-#{ref}", "Fix quarry build script")
    view |> element("#insp-worker-#{ref}") |> render_click()
    view |> element("#activity-back") |> render_click()
    assert has_element?(view, "#inspector-work", "Fix quarry build script")
  end

  @tag spec: "ontic.web.threads.req.activity_runs_on"
  test "Activity counts active workers and lists idle ones after them, each with Peek and Go",
       %{conn: conn} do
    {project, agent} = project_and_pm!()
    worker_agent = Agents.get("worker")
    version = Agents.current_version(worker_agent)
    u = System.unique_integer([:positive])
    busy = "busy-#{u}"
    done = "done-#{u}"

    session = fn ref, status ->
      Repo.insert!(%Session{
        agent_id: worker_agent.id,
        agent_version_id: version.id,
        kind: :worker,
        ticket_ref: ref,
        harness: :claude,
        model: "claude-opus-5-5",
        profile: "personal",
        domain: :personal,
        project_id: project.id,
        status: status
      })
    end

    running = session.(busy, :running)
    idle = session.(done, :idle)

    {:ok, _} =
      Ontic.Ledger.transact({:system, :test}, "Insert a running and an idle worker", fn _ ->
        base = %Worker{
          board: "cockpit",
          repo: "/tmp/cockpit",
          domain: :work,
          harness: :claude,
          status: :started,
          project_id: project.id,
          started_by_agent_id: agent.id
        }

        {:ok,
         [
           Repo.insert!(%{
             base
             | ticket_ref: busy,
               title: "Fold the fleet",
               stage: :working,
               session_id: running.id,
               session_ids: [running.id]
           }),
           Repo.insert!(%{
             base
             | ticket_ref: done,
               title: "Count active workers",
               stage: :pr_open,
               pr_number: 446,
               session_id: idle.id,
               session_ids: [idle.id]
           })
         ]}
      end)

    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)
    render_async(view)

    # The idle worker is listed but counted nowhere.
    assert has_element?(view, "#inspector-toggle[aria-label='Activity, 1 active']")

    view |> element("#inspector-toggle") |> render_click()
    render_async(view)

    assert has_element?(view, "#inspector-workers #insp-worker-#{busy}", "Working")
    refute has_element?(view, "#inspector-workers #insp-worker-#{done}")
    assert has_element?(view, "#inspector-idle-workers-title", "Idle")
    assert has_element?(view, "#inspector-idle-workers #insp-worker-#{done}", "PR open")

    # Each row ends in Peek (an eye) and Go (an arrow), named and titled.
    assert has_element?(
             view,
             "#insp-worker-#{done}-peek[aria-label='Peek at Count active workers'][title=Peek]"
           )

    assert has_element?(
             view,
             "#insp-worker-#{done}-go[href='/chat/#{done}'][title='Open thread']"
           )

    view |> element("#insp-worker-#{done}-peek") |> render_click()
    assert has_element?(view, "#worker-peek-drawer", "PR open")

    # A chat's own worker runs on this machine, so Peek names none.
    refute view |> element("#worker-peek-body") |> render() =~
             OnticWeb.ShellComponents.instance_name()
  end

  @tag spec: "ontic.web.threads.req.activity_runs_on"
  test "Activity rows say each worker's harness and model and follow Retry onto another harness",
       %{conn: conn} do
    {project, agent} = project_and_pm!()
    worker_agent = Agents.get("worker")
    version = Agents.current_version(worker_agent)
    u = System.unique_integer([:positive])
    ref = "runs-#{u}"
    grok_ref = "runs-grok-#{u}"

    worker_session = fn harness, model, profile, status ->
      Repo.insert!(%Session{
        agent_id: worker_agent.id,
        agent_version_id: version.id,
        kind: :worker,
        ticket_ref: ref,
        harness: harness,
        model: model,
        profile: profile,
        domain: :personal,
        project_id: project.id,
        status: status
      })
    end

    # What Ontic.Workers.Server says when a worker's session changes. A
    # session's status write is no Ledger change, so this alone moves a row.
    activity = fn ->
      Phoenix.PubSub.broadcast(Ontic.PubSub, Server.topic(), {:workers, :activity, ref})
    end

    first = worker_session.(:claude, "claude-opus-5-5", "personal", :running)

    write_worker = fn worker, changes ->
      {:ok, {_change, worker}} =
        Ontic.Ledger.transact({:system, :test}, "Change the worker", fn _ ->
          {:ok, Repo.update!(Ecto.Changeset.change(worker, changes))}
        end)

      worker
    end

    {:ok, {_change, [worker, _grok]}} =
      Ontic.Ledger.transact({:system, :test}, "Insert a worker on Claude and one queued", fn _ ->
        base = %Worker{
          board: "cockpit",
          repo: "/tmp/cockpit",
          domain: :work,
          stage: :working,
          project_id: project.id,
          started_by_agent_id: agent.id
        }

        {:ok,
         [
           Repo.insert!(%{
             base
             | ticket_ref: ref,
               title: "Show harness marks",
               harness: :claude,
               status: :started,
               session_id: first.id,
               session_ids: [first.id]
           }),
           Repo.insert!(%{
             base
             | ticket_ref: grok_ref,
               title: "Audit Grok retries",
               harness: :grok,
               model: "grok-4.7",
               profile: "personal",
               status: :queued
           })
         ]}
      end)

    {:ok, view, _html} = live(conn, "/chat/" <> agent.slug)
    render_async(view)
    view |> element("#inspector-toggle") |> render_click()
    render_async(view)

    row = "#insp-worker-#{ref}"
    assert has_element?(view, row <> " [data-harness-slot] [data-harness=claude]")
    assert has_element?(view, row <> " [data-model]", "Opus")
    assert spoken(view, row) == "Show harness marks Working, Opus, Claude"

    # A first-time queued worker has no session: its row reads its own
    # pick, and a model the harness names by number keeps its number.
    grok_row = "#insp-worker-#{grok_ref}"
    assert has_element?(view, grok_row <> " [data-harness-slot] [data-harness=grok]")
    assert spoken(view, grok_row) == "Audit Grok retries Queued, Grok 4.7, Grok"

    # A rotation starts a session the worker's row does not name. While the
    # row says it started, the newest session on the ticket still counts.
    Repo.update!(Ecto.Changeset.change(first, status: :ended, end_reason: :handed_off))
    second = worker_session.(:claude, "claude-sonnet-5-5", "personal", :running)
    activity.()
    assert has_element?(view, row <> " [data-model]", "Sonnet")

    # Retry on Codex rewrites the row's pick and leaves the ended session
    # in place until the new one starts.
    Repo.update!(Ecto.Changeset.change(second, status: :ended, end_reason: :quota))

    worker =
      write_worker.(worker,
        status: :starting,
        harness: :codex,
        model: "gpt-6.3-astra",
        profile: "team",
        session_id: nil
      )

    activity.()

    assert has_element?(view, row <> " [data-harness-slot] [data-harness=codex]")
    refute has_element?(view, row <> " [data-harness=claude]")
    assert spoken(view, row) == "Show harness marks Starting, Astra, Codex"

    view |> element(row) |> render_click()
    card_runs = "#insp-worker-card-#{ref}-runs [data-runs-on=line]"
    assert has_element?(view, card_runs <> " [data-harness=codex]")
    assert has_element?(view, card_runs, "Astra")
    assert has_element?(view, card_runs <> " [data-profile=team]")

    view |> element("#insp-worker-card-#{ref}-peek") |> render_click()
    peek_runs = "#worker-peek-runs-#{ref} [data-runs-on=line]"
    assert has_element?(view, "#worker-peek-mark-#{ref}[data-harness=codex]")
    assert has_element?(view, peek_runs <> " [data-harness=codex]")
    assert has_element?(view, peek_runs, "Astra")
    assert has_element?(view, peek_runs <> " [data-profile=team]")

    # A Retry that fails to launch, or leaves the queue, still reads its own
    # pick, not the old session's.
    for status <- [:failed, :dequeued] do
      worker = write_worker.(worker, status: status)

      assert %{runs_on: %{harness: :codex, model: "gpt-6.3-astra", profile: "team"}} =
               ThreadGuard.worker_view_by_ref(worker.ticket_ref)
    end

    # The retried session starts, then runs. Only Workers.Server's topic
    # says so, and the row moves from Starting to Working.
    view |> element("#worker-peek-close") |> render_click()
    view |> element("#activity-back") |> render_click()
    third = worker_session.(:codex, "gpt-6.3-astra", "team", :starting)
    write_worker.(worker, status: :started, session_id: third.id, session_ids: [third.id])
    assert spoken(view, row) == "Show harness marks Starting, Astra, Codex"

    Repo.update!(Ecto.Changeset.change(third, status: :running))
    activity.()
    assert spoken(view, row) == "Show harness marks Working, Astra, Codex"
  end

  # What a screen reader hears from an element: its text without the parts
  # marked aria-hidden, spaces collapsed.
  defp spoken(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.to_tree()
    |> spoken_text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp spoken_text(nodes) when is_list(nodes), do: Enum.map_join(nodes, &spoken_text/1)
  defp spoken_text(text) when is_binary(text), do: text

  defp spoken_text({_tag, attrs, children}),
    do: if({"aria-hidden", "true"} in attrs, do: "", else: spoken_text(children))

  defp spoken_text(_comment), do: ""
end
