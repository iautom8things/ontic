defmodule OnticWeb.Live.WorkersFlowsTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :workers

  import Phoenix.LiveViewTest
  import Ontic.RuntimeCase, only: [eventually: 2]

  alias Ontic.{Flows, Projects}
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

    # 1-click Cancel updates DB and UI cleanly.
    view |> element("#workers-flow-#{run.id}-cancel") |> render_click()
    assert Flows.get_run(run.id).status == :cancelled
    assert has_element?(view, "#workers-flow-#{run.id}[data-flow-status=cancelled]")
    refute has_element?(view, "#workers-flows-active")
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
end
