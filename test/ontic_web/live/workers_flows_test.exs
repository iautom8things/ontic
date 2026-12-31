defmodule OnticWeb.Live.WorkersFlowsTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :workers

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{FleetStub, Flows, Projects}
  alias OnticWeb.WorkerComponents

  setup :register_and_log_in_owner

  setup do
    Ontic.ToolsHelpers.clean_secrets(%{})
    Ontic.ToolsHelpers.seed!()
    :ok
  end

  defp fresh_project!(domain) do
    u = System.unique_integer([:positive])

    {:ok, project} =
      Projects.create(:owner, %{
        name: "FlowProj #{u}",
        slug: "flowproj-#{u}",
        domain: domain
      })

    project
  end

  @tag spec: "ontic.workers.req.flows_pubsub_and_ui"
  test "/workers renders #workers-flows with mini-SVG, expandable stage DAG, live PubSub updates, and 1-click Cancel",
       %{conn: conn} do
    project = fresh_project!(:work)
    other = fresh_project!(:work)

    {:ok, view, _html} = live(conn, ~p"/workers?project=#{project.slug}")
    render_async(view)
    refute has_element?(view, "#workers-flows")
    refute has_element?(view, "#workers-finished-flows-jump")

    # Start a flow for this project -> live PubSub mounts #workers-flows immediately.
    {:ok, run} =
      Flows.start_run(%{
        title: "Nightly schema check",
        mode: :fan_out_join,
        domain: :work,
        project_id: project.id,
        steps: [
          %{
            name: "migrations",
            role: "db",
            harness: "claude",
            stage_index: 0,
            prompt: "Check migrations"
          },
          %{
            name: "indexes",
            role: "perf",
            harness: "codex",
            stage_index: 0,
            prompt: "Check indexes"
          },
          %{name: "report", role: "lead", stage_index: 1, prompt: "Write report"}
        ]
      })

    # Another project's flow stays hidden under ?project=.
    {:ok, other_run} =
      Flows.start_run(%{
        title: "Other project flow",
        mode: :sequential,
        domain: :work,
        project_id: other.id,
        steps: [%{name: "check", stage_index: 0, prompt: "Check"}]
      })

    assert eventually(
             fn -> has_element?(view, "#workers-flows #workers-flow-#{run.id}") end,
             5_000
           )

    refute has_element?(view, "#workers-flow-#{other_run.id}")
    assert has_element?(view, "#workers-flows-active", "1 active")
    assert has_element?(view, "#workers-flow-#{run.id} [data-flow-mini-svg]")
    assert has_element?(view, "#workers-flow-#{run.id}", "Nightly schema check")

    # Toggle mini-SVG expands the vertical stage DAG.
    assert has_element?(view, "#workers-flow-#{run.id}-toggle[aria-expanded=false]")
    view |> element("#workers-flow-#{run.id}-toggle") |> render_click()
    assert has_element?(view, "#workers-flow-#{run.id}-toggle[aria-expanded=true]")
    assert has_element?(view, "#workers-flow-#{run.id}-dag", "Stage 1 · Fan-out (2)")
    assert has_element?(view, "#workers-flow-#{run.id}-dag", "Stage 2 · Join")

    # A step's tool shows on the page as it runs, with no change in the database.
    [step | _] = run.steps
    session_id = Ecto.UUID.generate()

    Ontic.Repo.update_all(
      from(s in Flows.Step, where: s.id == ^step.id),
      set: [status: :running, session_id: session_id]
    )

    {:ok, _} = Registry.register(Ontic.Flows.Live, session_id, %{tool: "Bash", tools: 2})
    Phoenix.PubSub.broadcast(Ontic.PubSub, Flows.topic(), {:flow_changed, run.id})
    row = "#workers-flow-#{run.id} [data-flow-step='#{step.name}'] [data-flow-activity]"
    assert eventually(fn -> has_element?(view, row, "Running a command · 2 tools") end, 5_000)

    Registry.update_value(Ontic.Flows.Live, session_id, &%{&1 | tools: 3})
    Phoenix.PubSub.broadcast(Ontic.PubSub, Flows.live_topic(), {:flow_activity, run.id})
    assert eventually(fn -> has_element?(view, row, "3 tools") end, 5_000)

    # 1-click Cancel updates DB and UI cleanly.
    view |> element("#workers-flow-#{run.id}-cancel") |> render_click()
    assert Flows.get_run(run.id).status == :cancelled

    assert has_element?(
             view,
             "#workers-finished-flows #workers-flow-#{run.id}[data-flow-status=cancelled]"
           )

    assert has_element?(view, "#workers-flow-#{run.id}-dag")
    refute has_element?(view, "#workers-flows")
    refute has_element?(view, "#workers-flows-active")
    jump = "#workers-finished-flows-jump[href='#workers-finished-flows']"
    assert has_element?(view, jump, "1 finished flow")
    refute has_element?(view, jump, "failed")
  end

  @tag spec: ["ontic.web.shell.req.hold_still", "ontic.workers.req.flows_pubsub_and_ui"]
  test "while the owner uses the lists a flow that ends says so in its place, and a new one waits last",
       %{conn: conn} do
    project = fresh_project!(:work)

    start = fn title ->
      {:ok, run} =
        Flows.start_run(%{
          title: title,
          mode: :sequential,
          domain: :work,
          project_id: project.id,
          steps: [%{name: "check", stage_index: 0, prompt: "Check"}]
        })

      "#workers-flow-#{run.id}"
    end

    [fails, cancelled, runs] = for title <- ~w(Fails Cancelled Runs), do: start.(title)
    "#workers-flow-" <> fails_id = fails

    set = fn fields ->
      Ontic.Repo.update_all(from(r in Flows.Run, where: r.id == ^fails_id), set: fields)
      Phoenix.PubSub.broadcast(Ontic.PubSub, Flows.topic(), {:flow_changed, fails_id})
    end

    began = DateTime.add(DateTime.utc_now(), -95)
    set.(status: :running, started_at: began)

    {:ok, view, _html} = live(conn, ~p"/workers?project=#{project.slug}")
    render_async(view)
    still = &render_hook(element(view, "#workers-hold"), "hold_still", %{"on" => &1})
    shown? = fn selector -> eventually(fn -> has_element?(view, selector) end, 5_000) end

    assert has_element?(view, fails <> "-clock")

    still.(true)
    set.(status: :failed, error: "The disk is full", finished_at: DateTime.add(began, 91))
    new = start.("New")

    # It says how it ended in the card it had: no line more or less, and Cancel flow is off.
    assert shown?.("#workers-new #{new}")
    assert has_element?(view, "#workers-flows #{fails}[data-flow-status=failed]", "Failed")
    assert has_element?(view, fails, "1:31")
    refute has_element?(view, fails <> "-clock")
    refute has_element?(view, fails <> "-outcome")
    assert has_element?(view, fails <> "-now")
    assert has_element?(view, fails <> "-cancel[disabled]")
    assert has_element?(view, "#workers-flows-active", "2 active")
    refute has_element?(view, "#workers-finished-flows-jump")

    # A press on Cancel that was on its way when it ended moves nothing.
    render_hook(view, "cancel_flow", %{"id" => fails_id})
    assert has_element?(view, "#toast-error-text", "That flow already finished.")
    assert has_element?(view, "#workers-flows #{fails}[data-flow-status=failed]")
    assert Flows.get_run(fails_id).status == :failed

    # One they cancel moves at once, and the others stay.
    view |> element(cancelled <> "-cancel") |> render_click()
    assert shown?.("#workers-finished-flows #{cancelled}[data-flow-status=cancelled]")
    assert has_element?(view, "#workers-flows #{fails}[data-flow-status=failed]")

    still.(false)
    assert shown?.("#workers-finished-flows #{fails}[data-flow-status=failed]")
    assert has_element?(view, fails <> "-outcome", "The disk is full")
    assert has_element?(view, "#workers-flows #{new}")
    assert has_element?(view, "#workers-flows #{runs}")
    refute has_element?(view, "#workers-new")
    assert has_element?(view, "#workers-finished-flows-jump", "2 finished flows, 1 failed")
  end

  @tag spec: ["ontic.workers.federated_list", "ontic.workers.req.flows_pubsub_and_ui"]
  test "the fourth enabled peer can be picked and its live work precedes finished flows",
       %{conn: conn} do
    FleetStub.use_stub!()
    FleetStub.peer!("birch", %{enabled: false})
    for name <- ~w(cedar harborbox linden), do: FleetStub.peer!(name)

    flows =
      for status <- ~w(completed failed cancelled queued running) do
        %{"id" => status, "title" => "Check #{status}", "status" => status}
      end

    worker = %{"ref" => "berths", "title" => "Sort the berth list", "state" => "running"}
    snapshot = %{"workers" => [worker], "flows" => flows}
    FleetStub.peer!("willow", %{status: :online, snapshot: snapshot})

    {:ok, view, _} = live(conn, ~p"/workers")
    render_async(view)
    refute has_element?(view, "#workers-instance-birch")

    for name <- ~w(cedar harborbox linden willow) do
      assert has_element?(view, "#workers-instance-#{name}")
    end

    view |> element("#workers-instance-willow") |> render_click()
    assert_patch(view, "/workers?instance=willow")
    render_async(view)
    assert has_element?(view, "#workers-instance-willow[aria-checked=true]")
    assert has_element?(view, "#workers-flows-active", "2 active")
    assert has_element?(view, "#workers-finished-flows-jump", "3 finished flows, 1 failed")
    assert has_element?(view, "#workers-finished-flows-jump .text-stuck-ink", "1 failed")

    assert has_element?(view, "#workers-flows ~ #workers-lists #worker-willow--berths")
    assert has_element?(view, "#workers-lists ~ #workers-finished-flows", "Finished flows")
    assert has_element?(view, "#workers-finished-flows", "5 flows in total")

    for status <- ~w(completed failed cancelled) do
      assert has_element?(
               view,
               "#workers-finished-flows [data-flow-card][data-flow-status=#{status}]"
             )
    end
  end

  @tag spec: "ontic.workers.req.flows_pubsub_and_ui"
  test "flows_section/1 renders remote peer flows with machine tag and no local cancel action" do
    remote =
      OnticWeb.FlowView.present(%{
        id: "rem-flow-1",
        instance: "homebox",
        domain: :work,
        project_slug: "ontic",
        title: "Fleet canary flow",
        mode: :parallel,
        status: :running,
        current_stage: 0,
        steps: [
          %{id: "s1", stage_index: 0, name: "probe", status: :running},
          %{id: "s2", stage_index: 0, name: "audit", status: :completed}
        ]
      })

    html = render_component(&WorkerComponents.flows_section/1, %{flows: [remote]})

    assert html =~ ~s(id="workers-flows")
    assert html =~ "Fleet canary flow"
    assert html =~ "homebox"
    assert html =~ "1 active"
    assert html =~ ~s(data-flow-mini-svg)
    refute html =~ "Cancel flow"
  end

  @tag spec: "ontic.web.shell.req.linked_edits"
  test "Cancel of a linked machine's flow shows at once that it waits, and says why it failed",
       %{conn: conn} do
    FleetStub.use_stub!()
    test = self()
    flow = %{"id" => "tide", "title" => "Check the tide", "status" => "running"}
    snapshot = %{"flows" => [flow], "capabilities" => %{"owner_edits" => true}}

    FleetStub.online!("willow", snapshot, fn conn ->
      send(test, {:asked, self(), conn.request_path})

      receive do
        :answer -> Req.Test.json(conn, %{"flow" => %{"id" => "tide", "status" => "cancelled"}})
        :time_out -> Req.Test.transport_error(conn, :timeout)
      end
    end)

    {:ok, view, _} = live(conn, ~p"/workers")
    render_async(view)
    cancel = "#workers-flow-remote-willow-tide-cancel"

    view |> element(cancel, "Cancel flow") |> render_click()
    assert_receive {:asked, peer, "/peer/v1/operator/flows/cancel"}
    assert has_element?(view, cancel <> "[disabled]", "Cancelling")

    # The page goes on, and a second tap asks nobody again.
    render_click(view, "cancel_flow", %{"id" => "tide", "instance" => "willow"})
    refute_receive {:asked, _, _}, 50
    send(peer, :time_out)
    render_async(view)
    assert has_element?(view, "#toast-error-text", "willow did not answer within 5 seconds.")

    view |> element(cancel <> ":not([disabled])", "Cancel flow") |> render_click()
    assert_receive {:asked, peer, _}
    send(peer, :answer)
    render_async(view)
    assert has_element?(view, "#toast-info-text", "Flow cancelled on willow.")
  end

  @tag spec: "ontic.workers.req.flows_pubsub_and_ui"
  test "?flow= opens the card of one flow, also of one that is not among the newest or is on a linked machine",
       %{conn: conn} do
    project = fresh_project!(:work)
    at = DateTime.utc_now()

    flow! = fn title, minutes ->
      Ontic.Repo.insert!(%Flows.Run{
        title: title,
        mode: :parallel,
        domain: :work,
        status: :completed,
        project_id: project.id,
        inserted_at: DateTime.add(at, -minutes, :minute)
      })
    end

    old = flow!.("Weigh the crane plans", 500)
    for n <- 1..21, do: flow!.("Newer #{n}", n)

    {:ok, view, _} = live(conn, ~p"/workers")
    render_async(view)
    refute has_element?(view, "#workers-flow-#{old.id}")
    refute has_element?(view, "#workers-flow-reveal")

    {:ok, view, _} = live(conn, ~p"/workers?flow=#{old.id}")
    render_async(view)
    assert has_element?(view, "#workers-flow-#{old.id}-toggle[aria-expanded=true]")
    assert has_element?(view, "#workers-flow-reveal[data-reveal='workers-flow-#{old.id}']")

    id = Ecto.UUID.generate()
    flow = %{"id" => id, "title" => "Read the gauges", "status" => "running", "domain" => "work"}
    FleetStub.peer!("willow", %{snapshot: Map.put(FleetStub.snapshot(), "flows", [flow])})
    {:ok, view, _} = live(conn, ~p"/workers?instance=willow&flow=#{id}")
    render_async(view)
    card = "workers-flow-remote-willow-#{id}"
    assert has_element?(view, "##{card}-toggle[aria-expanded=true]")
    assert has_element?(view, "#workers-flow-reveal[data-reveal='#{card}']")

    {:ok, view, _} = live(conn, ~p"/workers?flow=nothing")
    render_async(view)
    refute has_element?(view, "#workers-flow-reveal")
  end
end
