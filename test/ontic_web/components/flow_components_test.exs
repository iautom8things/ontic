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
    assert html =~ "Show full output"
    assert html =~ "No blockers found in auth middleware."
    assert html =~ "Open thread"
    assert html =~ "Cancel flow"
    assert html =~ "Timed out checking TLS ciphers"
    assert html =~ "Ask Operator"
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
    assert view.mini.width <= 288
  end

  @tag spec: "ontic.web.threads.req.cockpit_flows_and_peek"
  test "flow_mini_svg/1 gives each pill its name's width while a phone has the room, and says every name" do
    steps =
      for {name, stage} <- [
            {"Plan", 0},
            {"Compare every old and new shelf list", 1},
            {"Compare the harbour books", 1},
            {"Go", 2}
          ],
          do: %Step{id: name, stage_index: stage, name: name, status: :pending, attempt: 1}

    run = %Run{
      id: "run-names",
      title: "Shelves",
      mode: :fan_out_join,
      status: :running,
      steps: steps
    }

    mini = FlowView.present(run).mini
    [plan, compare, go] = Enum.map(mini.columns, & &1.pill_w)

    assert mini.width in 280..288
    assert go < plan and plan < compare

    assert mini.aria_label =~
             "Plan, Compare every old and new shelf list, Compare the harbour books"

    titles =
      (&FlowComponents.flow_mini_svg/1)
      |> render_component(%{flow: run})
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-flow-lane] title")
      |> Enum.map(&LazyHTML.text/1)

    assert Enum.map(steps, & &1.name) == titles
  end

  defp text(html, selector),
    do:
      html |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> LazyHTML.text() |> squish()

  defp squish(text), do: text |> String.split() |> Enum.join(" ")

  defp with_goals(run) do
    %{
      run
      | definition: %{
          "goal" => "Say if the release can go out.",
          "steps" => [%{"name" => "critic", "goal" => "Find blockers in auth."}]
        }
    }
  end

  @tag spec: "ontic.workers.req.flow_lines"
  test "a card says what the flow is for, what runs now and what each step found" do
    run = with_goals(sample_fan_out_join_run())
    [critic, builder, join] = run.steps
    builder = %{builder | prompt: "You are an architect. Check the build. Then report."}
    run = %{run | steps: [critic, builder, join]}
    activity = %{builder.session_id => %{tool: "Bash", tools: 14}}
    view = FlowView.present(run, activity: activity)

    folded = render_component(&FlowComponents.flow_card/1, id: "c", flow: view)
    assert text(folded, "#c-goal") == "Say if the release can go out."
    assert text(folded, "#c-now") == "builder Running a command · 14 tools"

    open = render_component(&FlowComponents.flow_card/1, id: "c", flow: view, expanded: true)
    refute open =~ "c-now"
    step = &"[data-flow-step=#{&1}] #{&2}"
    assert text(open, step.("critic", "[data-flow-goal]")) == "Find blockers in auth."

    assert text(open, step.("critic", "[data-flow-takeaway]")) ==
             "No blockers found in auth middleware."

    # Without a goal the prompt's own first sentence stands in.
    assert text(open, step.("builder", "[data-flow-goal]")) == "Check the build."

    assert text(open, step.("builder", "[data-flow-activity]")) ==
             "Running a command · 14 tools"

    assert text(open, step.("join", "[data-flow-activity]")) == "Waits for stage 1"

    # A tick moves the words alone: each keeps its one line.
    ticked = FlowView.put_activity(view, %{builder.session_id => %{tool: "Read", tools: 15}})
    assert ticked.now_line.doing =~ "15 tools"
    assert ticked.mini == view.mini

    unknown = FlowView.put_activity(view, %{builder.session_id => %{tool: "zz_wire", tools: 1}})
    assert unknown.now_line == %{step: "builder", doing: "Working · 1 tool"}
    assert FlowView.put_activity(view, %{}).now_line.doing == "Working"
  end

  @tag spec: "ontic.workers.req.flow_lines"
  test "an ended flow says how it ended, folded and at its gate, and a failure says why first" do
    [critic, builder, join] = sample_fan_out_join_run().steps
    done = &%{&1 | status: :completed, output: &2}

    run =
      sample_fan_out_join_run(%{
        status: :completed,
        steps: [
          critic,
          done.(builder, "It builds."),
          done.(join, "## Result\n\n**The release can go out.** Nothing blocks it.")
        ]
      })

    outcome = "The release can go out."
    # A flow from before goals says its steps instead.
    assert FlowView.present(run).goal == "3 steps: critic, builder, join"

    folded = render_component(&FlowComponents.flow_card/1, id: "c", flow: run)
    assert text(folded, "#c-outcome") == outcome
    open = render_component(&FlowComponents.flow_card/1, id: "c", flow: run, expanded: true)
    assert text(open, "#c-outcome") == ""
    assert text(open, "[data-flow-pipeline-gate] [data-flow-outcome]") == outcome

    failed = %{builder | status: :failed, prompt: "Check the build.", error: "The login ran out."}
    run = %{run | status: :failed, error: "raw", steps: [critic, failed]}
    folded = render_component(&FlowComponents.flow_card/1, id: "c", flow: run)
    assert text(folded, "#c-outcome") == "builder: The login ran out."
    open = render_component(&FlowComponents.flow_card/1, id: "c", flow: run, expanded: true)
    box = text(open, "[data-flow-step=builder]")
    {why, _} = :binary.match(box, "The login ran out.")
    {goal, _} = :binary.match(box, "Check the build.")
    {button, _} = :binary.match(box, "Open thread")
    assert why < goal and goal < button
    refute open =~ "Show full error"

    # A long reason is cut, and the whole of it is one tap away.
    long = String.duplicate("The disk is full. ", 40)
    run = %{run | steps: [critic, %{failed | error: long}]}
    open = render_component(&FlowComponents.flow_card/1, id: "c", flow: run, expanded: true)
    assert String.length(text(open, "[data-flow-step=builder] [data-flow-reason]")) <= 180
    assert open =~ "Show full error"
    assert open =~ String.trim(long)
  end

  @tag spec: "ontic.workers.req.flow_lines"
  test "a linked machine's own lines show, and an older one's flow draws as before" do
    peer = %{instance: "sparebox", title: "Audit", mode: :parallel, status: :running}

    view =
      FlowView.present(
        Map.merge(peer, %{
          id: "a",
          goal: "Find slow queries.",
          steps: [
            %{
              "id" => "s1",
              "name" => "Read the log",
              "stage_index" => 0,
              "status" => "running",
              "goal" => "List the ten slowest.",
              "activity" => "Searching the code · 3 tools"
            }
          ]
        })
      )

    assert view.goal == "Find slow queries."
    assert view.now_line == %{step: "Read the log", doing: "Searching the code · 3 tools"}
    assert [%{goal: "List the ten slowest."}] = view.steps
    assert FlowView.put_activity(view, %{}) == view

    old = FlowView.present(Map.merge(peer, %{id: "b", steps_total: 2, steps_running: 1}))
    assert {old.goal, old.now_line, old.outcome} == {nil, nil, nil}
    html = render_component(&FlowComponents.flow_card/1, id: "b", flow: old)
    for mark <- ~w(goal now outcome), do: refute(html =~ "data-flow-#{mark}")
  end
end
