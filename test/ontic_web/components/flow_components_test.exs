defmodule OnticWeb.Components.FlowComponentsTest do
  use OnticWeb.ConnCase, async: true

  @moduletag :web_threads

  import Phoenix.LiveViewTest

  alias Ontic.Flows.{Run, Step}
  alias OnticWeb.Components.FlowComponents
  alias OnticWeb.FlowView

  defp sample_fan_out_join_run(overrides \\ %{}) do
    now = DateTime.utc_now()
    helper_sid = Ecto.UUID.generate()

    steps = [
      %Step{
        id: "step-1",
        stage_index: 0,
        name: "critic",
        role: "skeptic",
        harness: "claude",
        status: :completed,
        attempt: 1,
        max_attempts: 2,
        session_id: helper_sid,
        output: "No blockers found in auth middleware.",
        started_at: DateTime.add(now, -45, :second),
        finished_at: DateTime.add(now, -20, :second),
        inserted_at: now
      },
      %Step{
        id: "step-2",
        stage_index: 0,
        name: "builder",
        role: "architect",
        harness: "codex",
        status: :running,
        attempt: 2,
        max_attempts: 3,
        session_id: Ecto.UUID.generate(),
        started_at: DateTime.add(now, -18, :second),
        inserted_at: DateTime.add(now, 1, :second)
      },
      %Step{
        id: "step-3",
        stage_index: 1,
        name: "join",
        role: "lead",
        harness: "claude",
        status: :pending,
        attempt: 0,
        max_attempts: 2,
        inserted_at: DateTime.add(now, 2, :second)
      }
    ]

    struct!(
      Run,
      Map.merge(
        %{
          id: "run-1234",
          title: "Release readiness review",
          mode: :fan_out_join,
          status: :running,
          domain: :work,
          current_stage: 0,
          started_at: DateTime.add(now, -45, :second),
          inserted_at: DateTime.add(now, -50, :second),
          steps: steps
        },
        overrides
      )
    )
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "flow_mini_svg/1 renders pure CSS-var branching Bezier curves, stage pills, join dot, and gate" do
    run = sample_fan_out_join_run()
    view = FlowView.present(run)

    assert length(view.mini.columns) == 2
    assert length(hd(view.mini.columns).lanes) == 2
    assert length(List.last(view.mini.columns).lanes) == 1
    assert hd(view.mini.columns).join_dot?
    refute List.last(view.mini.columns).join_dot?
    assert view.mini.aria_label =~ "Release readiness review"
    assert view.mini.aria_label =~ "Stage 1/2"

    html = render_component(&FlowComponents.flow_mini_svg/1, %{flow: run})

    assert html =~ ~s(data-flow-mini-svg)
    assert html =~ ~s(aria-hidden="true")
    assert html =~ ~s(data-flow-lane="completed")
    assert html =~ ~s(data-flow-lane="running")
    assert html =~ ~s(data-flow-lane="pending")
    assert html =~ ~s(data-flow-gate="running")
    assert html =~ "var(--o-live-ink)"
    assert html =~ "var(--o-live-wash)"
    assert html =~ " C "
    # Zero literal hex or rgb colors.
    refute html =~ ~r/#[0-9a-fA-F]{3,6}\b/
    refute html =~ ~r/\brgba?\(/i
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "flow_stage_pipeline/1 renders stages, harness marks, attempts, clocks, expandable output, failure Diagnose, helper link, and Cancel flow" do
    now = DateTime.utc_now()

    failed_step = %Step{
      id: "step-fail",
      stage_index: 0,
      name: "security",
      role: "auditor",
      harness: "codex",
      status: :failed,
      attempt: 2,
      max_attempts: 2,
      error: "Timed out checking TLS ciphers",
      started_at: DateTime.add(now, -30, :second),
      finished_at: DateTime.add(now, -5, :second),
      inserted_at: now
    }

    run = sample_fan_out_join_run()
    run = %{run | steps: run.steps ++ [failed_step]}

    html =
      render_component(&FlowComponents.flow_stage_pipeline/1, %{
        id: "pipe-test",
        flow: run,
        on_cancel: "cancel_flow"
      })

    assert html =~ ~s(id="pipe-test")
    assert html =~ "Stage 1 · Fan-out (3)"
    assert html =~ "Stage 2 · Join"
    assert html =~ "critic"
    assert html =~ "skeptic"
    assert html =~ "builder"
    assert html =~ "Attempt 2/3"
    assert html =~ "Show output"
    assert html =~ "No blockers found in auth middleware."
    assert html =~ "Open thread"
    assert html =~ "Cancel flow"
    assert html =~ "Timed out checking TLS ciphers"
    assert html =~ "Diagnose"
    assert html =~ "data-since="
    # Never pairs block with line-clamp.
    refute html =~ ~r/line-clamp-\d[^"]*block|block[^"]*line-clamp-\d/
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "flow_card/1 and flow_drawer/1 handle local and remote flows cleanly" do
    remote_flow = %{
      id: "rem-9",
      instance: "sparebox",
      down: true,
      domain: :work,
      project_slug: "cedar",
      title: "Remote deploy audit",
      mode: "parallel",
      status: "running",
      current_stage: 0,
      steps: [
        %{id: "rs-1", stage_index: 0, name: "lint", status: "completed"},
        %{id: "rs-2", stage_index: 0, name: "tests", status: "running"}
      ]
    }

    card_html =
      render_component(&FlowComponents.flow_card/1, %{
        id: "card-remote",
        flow: remote_flow,
        expanded: true
      })

    assert card_html =~ "Remote deploy audit"
    assert card_html =~ "sparebox"
    assert card_html =~ "Offline"
    # Remote flows cannot be cancelled locally.
    refute card_html =~ "Cancel flow"

    # Aggregate-count remote flow snapshot (from Fleet.Remote.flows/1, no step details).
    remote_summary = %{
      id: "rem-sum-1",
      instance: "mac-studio",
      down: false,
      domain: :work,
      project: "northwind",
      title: "Peer release checks",
      mode: :fan_out_join,
      status: :running,
      current_stage: 1,
      stages_total: 2,
      steps_total: 3,
      steps_completed: 2,
      steps_running: 1,
      steps_failed: 0
    }

    summary_view = FlowView.present(remote_summary)
    assert summary_view.stage_count == 2
    assert summary_view.stage_summary == "Stage 2/2"
    assert summary_view.counts.total == 3
    assert summary_view.counts.completed == 2
    assert summary_view.counts.running == 1
    assert length(summary_view.mini.columns) == 2

    local_run = sample_fan_out_join_run()

    drawer_html =
      render_component(&FlowComponents.flow_drawer/1, %{
        flow: local_run
      })

    assert drawer_html =~ ~s(id="flow-drawer")
    assert drawer_html =~ "Release readiness review"
    assert drawer_html =~ "grid-cols-1"
    assert drawer_html =~ "min-w-0"
    assert drawer_html =~ "Cancel flow"
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "flow_mini_svg/1 collapses >3 stages and >3 steps per stage without blowing width" do
    steps =
      for s <- 0..4, i <- 1..4 do
        %Step{
          id: "s-#{s}-#{i}",
          stage_index: s,
          name: "job-#{s}-#{i}",
          status: if(s == 0, do: :completed, else: :pending),
          attempt: 1,
          max_attempts: 2
        }
      end

    run = %Run{
      id: "run-big",
      title: "Five stage matrix",
      mode: :fan_out_join,
      status: :running,
      current_stage: 1,
      steps: steps
    }

    view = FlowView.present(run)
    assert length(view.mini.columns) == 3
    assert view.mini.width <= 340
  end
end
