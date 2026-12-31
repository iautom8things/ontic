defmodule OnticWeb.FlowView do
  @moduledoc """
  Pure view models and SVG geometry for visual `Ontic.Flows` pipelines across
  Inspector Work and `/workers`
  (`#workers-flows`).

  Handles both local `%Ontic.Flows.Run{}` structs and normalized remote peer
  flow maps without performing any database queries during rendering. Every
  SVG color uses `var(--o-*)` look tokens with zero literal colors.
  """

  alias Ontic.{Activity, Diagnose}
  alias Ontic.Agents.Presence
  alias Ontic.Fleet.Remote
  alias Ontic.Flows.{Gist, Run}
  alias Ontic.Harness.Models

  @known_harnesses Map.new(Models.harnesses(), &{Atom.to_string(&1), &1})
  @known_modes %{
    "sequential" => :sequential,
    "parallel" => :parallel,
    "fan_out_join" => :fan_out_join
  }
  @known_run_statuses %{
    "queued" => :queued,
    "running" => :running,
    "completed" => :completed,
    "failed" => :failed,
    "cancelled" => :cancelled
  }
  @known_step_statuses %{
    "pending" => :pending,
    "running" => :running,
    "completed" => :completed,
    "failed" => :failed,
    "cancelled" => :cancelled
  }
  @known_domains %{"work" => :work, "personal" => :personal}

  # The room for the small picture in a card on the phone.
  @mini_width 288

  @doc """
  Normalizes a local `%Ontic.Flows.Run{}` or remote peer flow map into a
  complete view model including grouped stages and precomputed mini-SVG
  geometry. Passes already-presented views through untouched.
  """
  @spec ensure(Run.t() | map(), keyword()) :: map()
  def ensure(run, opts \\ [])
  def ensure(%{__flow_view__: true} = view, _opts), do: view
  def ensure(run, opts), do: present(run, opts)

  @doc "Builds a list of flow view models ordered active-first then newest-first."
  @spec present_list([Run.t() | map()], keyword()) :: [map()]
  def present_list(runs, opts \\ []) when is_list(runs) do
    projects = Keyword.get(opts, :projects, %{})
    now = Keyword.get(opts, :now, DateTime.utc_now())
    activity = Keyword.get(opts, :activity, %{})

    runs
    |> Enum.map(fn run ->
      pid = field(run, :project_id)
      proj = if is_binary(pid), do: Map.get(projects, pid)
      present(run, project: proj, now: now, activity: activity)
    end)
    |> Enum.sort_by(&sort_key/1)
  end

  @doc """
  Reads normalized remote peer flows from `Ontic.Fleet.Remote.flows/1` when
  exported, falling back to an empty list cleanly when running without the
  fleet snapshot extension.
  """
  @spec remote_flows([map()], keyword()) :: [map()]
  def remote_flows(peers, opts \\ []) when is_list(peers) do
    raw =
      if Code.ensure_loaded?(Remote) and function_exported?(Remote, :flows, 1) do
        apply(Remote, :flows, [peers])
      else
        []
      end

    present_list(raw, opts)
  end

  @doc """
  Builds a single flow view model from a `%Ontic.Flows.Run{}` or a remote flow
  map. `:activity` is what `Ontic.Flows.activity/1` answered for it.

  Beside the state it says the work in plain lines: `goal` (else what the
  steps are), `now_line` while it runs and `outcome` once it ended, and for
  each step `goal` (else its prompt's first sentence), `activity`,
  `takeaway` and `reason`. A linked machine sends its own lines, and an older
  one sends none.
  """
  @spec present(Run.t() | map(), keyword()) :: map()
  def present(run, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    project = Keyword.get(opts, :project)

    run_id = to_string(field(run, :run_id) || field(run, :id) || "")
    instance = non_empty(field(run, :instance))
    remote? = field(run, :remote?) == true or is_binary(instance)
    down? = field(run, :down) == true or field(run, :down?) == true

    dom_id =
      if remote? and is_binary(instance),
        do: "remote-#{sanitize_id(instance)}-#{sanitize_id(run_id)}",
        else: sanitize_id(run_id)

    status = cast_run_status(field(run, :status))
    mode = cast_mode(field(run, :mode))
    domain = cast_domain(field(run, :domain))
    title = non_empty(field(run, :title)) || "Flow"
    active? = status in [:queued, :running]

    activity = Keyword.get(opts, :activity, %{})
    goals = if is_struct(run, Run), do: Run.step_goals(run), else: %{}

    raw_steps =
      case field(run, :steps) do
        list when is_list(list) -> list
        _ -> []
      end

    steps =
      raw_steps
      |> Enum.map(&present_step(&1, goals, activity, remote?, now))
      |> Enum.sort_by(fn s -> {s.stage_index, s.inserted_unix, s.name} end)

    raw_stage = field(run, :current_stage) || 0
    current_stage = if is_integer(raw_stage) and raw_stage >= 0, do: raw_stage, else: 0
    stages = build_stages(steps, status, run, current_stage)
    stage_count = max(length(stages), 1)
    display_stage = min(current_stage + 1, stage_count)

    counts = step_counts(steps, run)
    started_at = parse_dt(field(run, :started_at))
    finished_at = parse_dt(field(run, :finished_at))
    inserted_at = parse_dt(field(run, :inserted_at))
    elapsed_since = if active?, do: started_at || inserted_at

    duration_words =
      if not active? and match?(%DateTime{}, started_at) and match?(%DateTime{}, finished_at) do
        ms = max(DateTime.diff(finished_at, started_at, :millisecond), 0)
        Activity.duration(ms)
      end

    project_slug =
      (project && Map.get(project, :slug)) || non_empty(field(run, :project_slug)) ||
        non_empty(field(run, :project))

    project_name = (project && Map.get(project, :name)) || project_slug
    parent_thread_id = non_empty(field(run, :parent_thread_id))

    parent_path =
      cond do
        remote? -> nil
        is_binary(parent_thread_id) -> "/chat/" <> parent_thread_id
        true -> nil
      end

    lamp = run_lamp(status, counts)

    view = %{
      __flow_view__: true,
      id: dom_id,
      run_id: run_id,
      remote?: remote?,
      instance: instance,
      down?: down?,
      title: title,
      goal: flow_goal(run, steps),
      now_line: now_line(status, steps),
      outcome: outcome(status, stages, field(run, :error)),
      mode: mode,
      mode_label: mode_label(mode),
      status: status,
      active?: active?,
      can_cancel?: active? and (not remote? or field(run, :can_cancel?) == true),
      domain: domain,
      project_id: non_empty(field(run, :project_id)),
      project_slug: project_slug,
      project_name: project_name,
      parent_thread_id: parent_thread_id,
      parent_path: parent_path,
      current_stage: current_stage,
      stage_count: stage_count,
      display_stage: display_stage,
      stage_summary: "Stage #{display_stage}/#{stage_count}",
      steps: steps,
      stages: stages,
      counts: counts,
      lamp: lamp,
      error: non_empty(field(run, :error)),
      started_at: started_at,
      finished_at: finished_at,
      inserted_at: inserted_at,
      elapsed_since: elapsed_since,
      duration_words: duration_words,
      now: now
    }

    Map.put(view, :mini, mini_flow(view))
  end

  @doc """
  The same view with what its running steps do now, from
  `Ontic.Flows.activity/1`. A linked machine's flow keeps the lines it sent.
  """
  @spec put_activity(map(), map()) :: map()
  def put_activity(%{active?: true, remote?: false} = view, activity) do
    put = fn steps ->
      Enum.map(steps, &%{&1 | activity: step_activity(&1.status, &1.session_id, activity)})
    end

    steps = put.(view.steps)
    stages = Enum.map(view.stages, &%{&1 | steps: put.(&1.steps)})
    %{view | steps: steps, stages: stages, now_line: now_line(view.status, steps)}
  end

  def put_activity(view, _activity), do: view

  @doc """
  The card `drawn` of a flow that has ended since, as `ended` says, while the owner uses the
  list (ontic.web.shell.req.hold_still). It says how the flow stands, its clocks are still and
  it cannot be cancelled, but no line comes or goes, so it keeps its height.
  """
  @spec ended_in_place(map(), map()) :: map()
  def ended_in_place(%{drawn: _} = card, _ended), do: card

  def ended_in_place(drawn, ended) do
    took =
      if drawn.elapsed_since && ended.finished_at,
        do: Activity.duration(DateTime.diff(ended.finished_at, drawn.elapsed_since, :millisecond))

    now = Map.new(ended.steps, &{&1.id, &1})
    steps = &Enum.map(&1, fn step -> step_in_place(step, now[step.id]) end)

    drawn
    |> Map.merge(Map.take(ended, [:status, :active?, :can_cancel?, :lamp, :mini, :stage_summary]))
    |> Map.merge(%{
      elapsed_since: nil,
      duration_words: took,
      steps: steps.(drawn.steps),
      stages: Enum.map(drawn.stages, &%{&1 | steps: steps.(&1.steps)}),
      drawn: Map.take(drawn, [:lamp, :can_cancel?])
    })
  end

  defp step_in_place(step, nil), do: step

  defp step_in_place(step, now) do
    said = Map.take(now, [:duration_words, :lamp_kind, :lamp_words, :elapsed_since])
    step |> Map.merge(said) |> Map.put(:icon, now.status)
  end

  @doc """
  Computes pure SVG geometry for the compact branching mini-flowchart
  (`FlowComponents.flow_mini_svg/1`): origin anchor (`●`) fanning via Bezier
  curves into parallel stage step pills, converging into join stages, and
  ending at the completion gate.
  """
  @spec mini_flow(map()) :: map()
  def mini_flow(view) when is_map(view) do
    stages = Map.get(view, :stages, [])
    visible = collapse_stages_for_mini(stages)
    stage_count = length(visible)

    stage_lanes = Enum.map(visible, &mini_lanes_for_stage/1)

    max_lanes =
      stage_lanes
      |> Enum.map(&length/1)
      |> Enum.max(fn -> 1 end)

    pitch = 20
    top_y = 12
    main_y = top_y + div((max_lanes - 1) * pitch, 2)
    last_y = top_y + (max_lanes - 1) * pitch

    pill_h = 16

    fork_span = if stage_count <= 2, do: 24, else: 18
    straight_span = if stage_count <= 2, do: 14, else: 10
    x_origin = 9

    spans =
      for lanes <- stage_lanes, do: if(length(lanes) > 1, do: fork_span, else: straight_span)

    # What the pills may take together, so that a phone shows the picture at its whole size.
    room = @mini_width - (x_origin + 4) - 2 * Enum.sum(spans) - 4 * (stage_count - 1) - 32
    pill_widths = stage_lanes |> Enum.map(&mini_pill_width/1) |> fit(room)

    {columns, cursor_x} =
      visible
      |> Enum.zip([stage_lanes, spans, pill_widths] |> Enum.zip())
      |> Enum.with_index()
      |> Enum.map_reduce(x_origin + 4, fn {{stage, {lanes, span, pill_w}}, idx}, x_start ->
        m = length(lanes)
        x_pill_l = x_start + span
        x_pill_r = x_pill_l + pill_w
        x_end = x_pill_r + span

        stage_top = main_y - div((m - 1) * pitch, 2)

        positioned =
          lanes
          |> Enum.with_index()
          |> Enum.map(fn {lane, i} ->
            y = stage_top + i * pitch
            cx_l = div(x_start + x_pill_l, 2)
            cx_r = div(x_pill_r + x_end, 2)

            fork_path =
              if y == main_y,
                do: "M #{x_start},#{main_y} L #{x_pill_l},#{y}",
                else: "M #{x_start},#{main_y} C #{cx_l},#{main_y} #{cx_l},#{y} #{x_pill_l},#{y}"

            conv_path =
              if y == main_y,
                do: "M #{x_pill_r},#{y} L #{x_end},#{main_y}",
                else: "M #{x_pill_r},#{y} C #{cx_r},#{y} #{cx_r},#{main_y} #{x_end},#{main_y}"

            Map.merge(lane, %{
              y: y,
              pill_y: y - div(pill_h, 2),
              fork_path: fork_path,
              conv_path: conv_path
            })
          end)

        col = %{
          index: idx,
          stage_index: stage.index,
          status: stage.status,
          x_start: x_start,
          x_pill_l: x_pill_l,
          x_pill_r: x_pill_r,
          x_end: x_end,
          pill_w: pill_w,
          pill_h: pill_h,
          lanes: positioned,
          curves_order: Enum.reverse(positioned),
          join_dot?: idx < stage_count - 1,
          join_stroke: stage_stroke(stage.status)
        }

        next_start = if idx < stage_count - 1, do: x_end + 4, else: x_end
        {col, next_start}
      end)

    x_gate = cursor_x + 10
    gate_label_y = max(main_y + 19, last_y + 9)
    height = max(last_y + 12, gate_label_y + 6)
    width = x_gate + 22

    gate_state =
      case view.status do
        :completed -> :completed
        :failed -> :failed
        :cancelled -> :cancelled
        :running -> :running
        _ -> :queued
      end

    gate_label =
      case gate_state do
        :completed -> "Done"
        :failed -> "Failed"
        :cancelled -> "Cancelled"
        _ -> view.stage_summary
      end

    aria_label = build_aria_label(view)

    %{
      width: width,
      height: height,
      main_y: main_y,
      x_origin: x_origin,
      origin_hollow?: view.status == :queued,
      columns: columns,
      x_gate: x_gate,
      gate_state: gate_state,
      gate_label: gate_label,
      gate_label_y: gate_label_y,
      aria_label: aria_label
    }
  end

  @doc "Builds a `Diagnose.failure/1` payload for a failed flow step."
  @spec step_failure(map(), map(), String.t()) :: map()
  def step_failure(flow, step, page \\ "/workers") do
    Diagnose.failure(
      what: "Flow step #{step.name} in #{flow.title}",
      error: step.error || "Step failed.",
      at: step.finished_at || step.started_at || DateTime.utc_now(),
      records:
        Enum.reject(
          [
            {"flow_run", flow.run_id},
            {"flow_step", step.id},
            {"session", step.session_id}
          ],
          &(elem(&1, 1) in [nil, ""])
        ),
      modules: ["Ontic.Flows", "Ontic.Flows.Reducer"],
      page: page
    )
  end

  @doc "Builds a `Diagnose.failure/1` payload for a failed flow run."
  @spec run_failure(map(), String.t()) :: map()
  def run_failure(flow, page \\ "/workers") do
    Diagnose.failure(
      what: "Flow #{flow.title}",
      error: flow.error || "Flow failed.",
      at: flow.finished_at || flow.started_at || DateTime.utc_now(),
      records: [{"flow_run", flow.run_id}],
      modules: ["Ontic.Flows", "Ontic.Flows.Reducer"],
      page: page
    )
  end

  ## Stage & step helpers

  # Without a goal the step names say what the flow does.
  defp flow_goal(run, steps) do
    said = if is_struct(run, Run), do: Run.goal(run), else: Gist.line(field(run, :goal))

    case {said, steps} do
      {nil, []} ->
        nil

      {nil, [step]} ->
        step.goal

      {nil, steps} ->
        Gist.line("#{length(steps)} steps: #{Enum.map_join(steps, ", ", & &1.name)}")

      {said, _steps} ->
        said
    end
  end

  # One line for as long as the flow runs, so a card keeps its height.
  defp now_line(_status, []), do: nil
  defp now_line(:queued, _steps), do: %{step: nil, doing: "Waiting to start"}

  defp now_line(:running, steps) do
    case Enum.filter(steps, &(&1.status == :running)) do
      [] ->
        %{step: nil, doing: "Starting the next step"}

      [step] ->
        %{step: step.name, doing: step.activity}

      [step | more] ->
        %{step: step.name, doing: "#{step.activity} · #{length(more)} more running"}
    end
  end

  defp now_line(_ended, _steps), do: nil

  # What the last stage found. Steps that end side by side each say theirs.
  defp outcome(:completed, stages, _error) do
    case stages |> List.last(%{steps: []}) |> Map.get(:steps) |> Enum.filter(& &1.takeaway) do
      [] -> nil
      [step] -> step.takeaway
      steps -> steps |> Enum.map_join(" ", &"#{&1.name}: #{&1.takeaway}") |> Gist.line()
    end
  end

  defp outcome(:failed, stages, error) do
    stages
    |> Enum.flat_map(& &1.steps)
    |> Enum.find(&(&1.status == :failed and &1.reason))
    |> case do
      nil -> Gist.line(error)
      step -> "#{step.name}: #{step.reason}"
    end
  end

  defp outcome(:cancelled, _stages, error), do: Gist.line(error)
  defp outcome(_active, _stages, _error), do: nil

  # Words for the bare tool name and the count, never what the tool was asked.
  defp step_activity(:running, nil, _activity), do: "Starting"

  defp step_activity(:running, session_id, activity) do
    case activity[session_id] do
      %{tool: tool, tools: n} when is_binary(tool) ->
        "#{Activity.doing(tool) || Presence.word(:working)} · #{n} #{if n == 1, do: "tool", else: "tools"}"

      %{} ->
        "Thinking"

      nil ->
        Presence.word(:working)
    end
  end

  defp step_activity(_status, _session_id, _activity), do: nil

  defp present_step(step, goals, activity, remote?, now) do
    id = to_string(field(step, :id) || field(step, :name) || "")
    stage_index = field(step, :stage_index) || 0
    name = non_empty(field(step, :name)) || "Step"
    role = non_empty(field(step, :role))
    status = cast_step_status(field(step, :status))
    harness = cast_harness(field(step, :harness))
    attempt = field(step, :attempt) || 0
    max_attempts = field(step, :max_attempts) || 2
    session_id = non_empty(field(step, :session_id))
    thread_id = non_empty(field(step, :thread_id))
    output = non_empty(field(step, :output))
    error = non_empty(field(step, :error))
    started_at = parse_dt(field(step, :started_at))
    finished_at = parse_dt(field(step, :finished_at))
    inserted_at = parse_dt(field(step, :inserted_at))

    elapsed_since = if status == :running, do: started_at || inserted_at

    duration_words =
      if status != :running and match?(%DateTime{}, started_at) and
           match?(%DateTime{}, finished_at) do
        ms = max(DateTime.diff(finished_at, started_at, :millisecond), 0)
        Activity.duration(ms)
      end

    helper_path =
      if not remote? and is_binary(session_id) do
        "/chat/" <> session_id
      end

    {lamp_kind, lamp_words} = step_lamp(status)

    doing =
      if remote?,
        do:
          if(status == :running, do: Gist.line(field(step, :activity)) || Presence.word(:working)),
        else: step_activity(status, session_id, activity)

    takeaway =
      if status == :completed, do: Gist.line(field(step, :takeaway)) || Gist.takeaway(output)

    %{
      id: id,
      dom_id: sanitize_id(id),
      stage_index: stage_index,
      name: name,
      goal: goals[name] || Gist.line(field(step, :goal)) || Gist.ask(field(step, :prompt)),
      activity: doing,
      takeaway: takeaway,
      reason: if(status == :failed, do: Gist.line(error)),
      role: role,
      status: status,
      harness: harness,
      attempt: attempt,
      max_attempts: max_attempts,
      session_id: session_id,
      thread_id: thread_id,
      helper_path: helper_path,
      output: output,
      error: error,
      started_at: started_at,
      finished_at: finished_at,
      inserted_at: inserted_at,
      inserted_unix:
        if(match?(%DateTime{}, inserted_at),
          do: DateTime.to_unix(inserted_at, :microsecond),
          else: 0
        ),
      elapsed_since: elapsed_since,
      duration_words: duration_words,
      lamp_kind: lamp_kind,
      lamp_words: lamp_words,
      stroke: step_stroke(status),
      dash: step_dash(status),
      now: now
    }
  end

  defp build_stages([], run_status, run, current_stage) do
    total_stages = max(non_neg_int(field(run, :stages_total)) || 1, 1)

    for idx <- 0..(total_stages - 1) do
      stage_status =
        cond do
          run_status == :completed -> :completed
          run_status == :cancelled and idx >= current_stage -> :cancelled
          idx < current_stage -> :completed
          idx == current_stage -> run_status_to_stage_status(run_status)
          true -> :pending
        end

      dashed? = stage_status in [:running, :pending]

      %{
        index: idx,
        display_index: idx + 1,
        label: "Stage #{idx + 1}",
        parallel?: false,
        status: stage_status,
        steps: [],
        bridge_stroke: stage_stroke(stage_status),
        bridge_dashed?: dashed?,
        bridge_dash: if(dashed?, do: "3.5 2.5", else: nil)
      }
    end
  end

  defp build_stages(steps, _run_status, _run, _current_stage) do
    grouped =
      steps
      |> Enum.group_by(& &1.stage_index)
      |> Enum.sort_by(&elem(&1, 0))

    {stages, _prev_parallel?} =
      Enum.map_reduce(grouped, false, fn {idx, stage_steps}, prev_parallel? ->
        parallel? = length(stage_steps) > 1
        status = derive_stage_status(stage_steps)
        dashed? = status in [:running, :pending]

        label =
          cond do
            parallel? -> "Stage #{idx + 1} · Fan-out (#{length(stage_steps)})"
            prev_parallel? -> "Stage #{idx + 1} · Join"
            true -> "Stage #{idx + 1}"
          end

        stage = %{
          index: idx,
          display_index: idx + 1,
          label: label,
          parallel?: parallel?,
          status: status,
          steps: stage_steps,
          bridge_stroke: stage_stroke(status),
          bridge_dashed?: dashed?,
          bridge_dash: if(dashed?, do: "3.5 2.5", else: nil)
        }

        {stage, parallel?}
      end)

    stages
  end

  defp collapse_stages_for_mini(stages) when length(stages) <= 3, do: stages

  defp collapse_stages_for_mini(stages) do
    first = hd(stages)
    last = List.last(stages)
    middle = stages |> Enum.drop(1) |> Enum.drop(-1)
    middle_steps = Enum.flat_map(middle, & &1.steps)
    middle_status = derive_stage_status(middle_steps)

    summary_stage = %{
      index: -1,
      display_index: 0,
      label: "#{length(middle)} more",
      parallel?: length(middle_steps) > 1,
      status: middle_status,
      steps: middle_steps,
      collapsed_count: length(middle)
    }

    [first, summary_stage, last]
  end

  defp mini_lanes_for_stage(%{steps: [], status: status, display_index: n}) do
    [mini_lane_spec(status, "S#{n}")]
  end

  defp mini_lanes_for_stage(%{steps: []}) do
    [mini_lane_spec(:pending, "0")]
  end

  defp mini_lanes_for_stage(%{collapsed_count: count, status: status}) when is_integer(count) do
    [mini_lane_spec(status, "+#{count} stg")]
  end

  defp mini_lanes_for_stage(%{steps: steps}) when length(steps) <= 3 do
    Enum.map(steps, fn step ->
      mini_lane_spec(step.status, String.trim(step.name))
    end)
  end

  defp mini_lanes_for_stage(%{steps: steps}) do
    counts = step_counts(steps)

    lanes =
      []
      |> maybe_add_lane(counts.failed > 0, mini_lane_spec(:failed, "#{counts.failed} fail"))
      |> maybe_add_lane(counts.running > 0, mini_lane_spec(:running, "#{counts.running} run"))
      |> maybe_add_lane(
        counts.completed > 0,
        mini_lane_spec(:completed, "#{counts.completed} done")
      )
      |> maybe_add_lane(
        counts.pending > 0 and counts.failed + counts.running + counts.completed < 3,
        mini_lane_spec(:pending, "#{counts.pending} wait")
      )
      |> Enum.take(3)

    if lanes == [], do: [mini_lane_spec(:cancelled, "#{length(steps)}")], else: lanes
  end

  defp maybe_add_lane(list, true, lane), do: list ++ [lane]
  defp maybe_add_lane(list, false, _lane), do: list

  defp mini_lane_spec(:completed, label) do
    %{
      kind: :completed,
      label: label,
      stroke: "var(--o-live-ink)",
      fill: "var(--o-live-wash)",
      pill_stroke: "var(--o-live-ink)",
      pill_stroke_op: "0.42",
      text_color: "var(--o-live-ink)",
      dash: nil
    }
  end

  defp mini_lane_spec(:failed, label) do
    %{
      kind: :failed,
      label: label,
      stroke: "var(--o-stuck-ink)",
      fill: "var(--o-stuck-wash)",
      pill_stroke: "var(--o-stuck-ink)",
      pill_stroke_op: "0.42",
      text_color: "var(--o-stuck-ink)",
      dash: nil
    }
  end

  defp mini_lane_spec(:running, label) do
    %{
      kind: :running,
      label: label,
      stroke: "var(--o-live-ink)",
      fill: "var(--o-well)",
      pill_stroke: "var(--o-live-ink)",
      pill_stroke_op: "0.65",
      text_color: "var(--o-ink)",
      dash: "3.5 2.5"
    }
  end

  defp mini_lane_spec(:cancelled, label) do
    %{
      kind: :cancelled,
      label: label,
      stroke: "var(--o-line-strong)",
      fill: "var(--o-well)",
      pill_stroke: "var(--o-line-strong)",
      pill_stroke_op: "0.85",
      text_color: "var(--o-graphite)",
      dash: nil
    }
  end

  defp mini_lane_spec(_pending, label) do
    %{
      kind: :pending,
      label: label,
      stroke: "var(--o-edge)",
      fill: "var(--o-well)",
      pill_stroke: "var(--o-edge)",
      pill_stroke_op: "0.75",
      text_color: "var(--o-ink-2)",
      dash: "3 2.5"
    }
  end

  # The glyph, the longest name in the stage and the round end. The page cuts a name that a
  # wider font makes longer than this.
  defp mini_pill_width(lanes) do
    longest = lanes |> Enum.map(&String.length(&1.label)) |> Enum.max()
    ceil(24 + longest * 6.4)
  end

  # The widest pills give way first, all to the same width.
  defp fit(widths, room) do
    if Enum.sum(widths) <= room do
      widths
    else
      cap = widths |> Enum.sort() |> cap(room)
      Enum.map(widths, &min(&1, cap))
    end
  end

  defp cap([least | more] = widths, room) do
    even = div(room, length(widths))
    if least < even, do: cap(more, room - least), else: even
  end

  defp derive_stage_status(steps) do
    statuses = Enum.map(steps, & &1.status)

    cond do
      :failed in statuses -> :failed
      :running in statuses -> :running
      statuses != [] and Enum.all?(statuses, &(&1 == :completed)) -> :completed
      statuses != [] and Enum.all?(statuses, &(&1 == :cancelled)) -> :cancelled
      :completed in statuses -> :running
      true -> :pending
    end
  end

  defp run_status_to_stage_status(:completed), do: :completed
  defp run_status_to_stage_status(:failed), do: :failed
  defp run_status_to_stage_status(:cancelled), do: :cancelled
  defp run_status_to_stage_status(:running), do: :running
  defp run_status_to_stage_status(_), do: :pending

  defp step_counts([], run) do
    total = non_neg_int(field(run, :steps_total)) || 0
    completed = non_neg_int(field(run, :steps_completed)) || 0
    running = non_neg_int(field(run, :steps_running)) || 0
    failed = non_neg_int(field(run, :steps_failed)) || 0
    pending = max(total - completed - running - failed, 0)

    %{
      total: total,
      completed: completed,
      running: running,
      failed: failed,
      pending: pending,
      cancelled: 0
    }
  end

  defp step_counts(steps, _run), do: step_counts(steps)

  defp step_counts(steps) do
    Enum.reduce(
      steps,
      %{total: 0, completed: 0, running: 0, failed: 0, pending: 0, cancelled: 0},
      fn step, acc ->
        acc
        |> Map.update!(:total, &(&1 + 1))
        |> Map.update!(step.status, &(&1 + 1))
      end
    )
  end

  defp run_lamp(:running, counts) do
    if counts.running > 0,
      do: %{kind: "live", words: "Running (#{counts.completed}/#{counts.total})"},
      else: %{kind: "live", words: "Running"}
  end

  defp run_lamp(:queued, _counts), do: %{kind: "quiet", words: "Queued"}
  defp run_lamp(:completed, _counts), do: %{kind: "done", words: "Done"}
  defp run_lamp(:failed, _counts), do: %{kind: "stuck", words: "Failed"}
  defp run_lamp(:cancelled, _counts), do: %{kind: "quiet", words: "Cancelled"}

  defp step_lamp(:running), do: {"live", "Running"}
  defp step_lamp(:completed), do: {"done", "Done"}
  defp step_lamp(:failed), do: {"stuck", "Failed"}
  defp step_lamp(:cancelled), do: {"quiet", "Cancelled"}
  defp step_lamp(_pending), do: {"quiet", "Pending"}

  defp step_stroke(:completed), do: "var(--o-live-ink)"
  defp step_stroke(:failed), do: "var(--o-stuck-ink)"
  defp step_stroke(:running), do: "var(--o-live-ink)"
  defp step_stroke(:cancelled), do: "var(--o-line-strong)"
  defp step_stroke(_pending), do: "var(--o-edge)"

  defp step_dash(:running), do: "3.5 2.5"
  defp step_dash(:pending), do: "3 2.5"
  defp step_dash(_), do: nil

  defp stage_stroke(:completed), do: "var(--o-live-ink)"
  defp stage_stroke(:failed), do: "var(--o-stuck-ink)"
  defp stage_stroke(:running), do: "var(--o-live-ink)"
  defp stage_stroke(:cancelled), do: "var(--o-line-strong)"
  defp stage_stroke(_), do: "var(--o-edge)"

  @doc "How a flow runs its steps, in words."
  @spec mode_label(:fan_out_join | :parallel | :sequential) :: String.t()
  def mode_label(:fan_out_join), do: "Fan-out join"
  def mode_label(:parallel), do: "Parallel"
  def mode_label(:sequential), do: "Sequential"

  defp build_aria_label(view) do
    c = view.counts

    parts =
      [
        view.title,
        view.mode_label,
        view.stage_summary,
        if(c.failed > 0, do: "#{c.failed} failed"),
        if(c.running > 0, do: "#{c.running} running"),
        if(c.completed > 0, do: "#{c.completed} done"),
        if(c.pending > 0, do: "#{c.pending} pending"),
        step_names(view.stages)
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join(parts, ", ")
  end

  defp step_names(stages) do
    case for stage <- stages, step <- stage.steps, do: step.name do
      [] -> nil
      names -> "steps: " <> Enum.join(names, ", ")
    end
  end

  defp sort_key(view) do
    rank =
      case view.status do
        :running -> 0
        :queued -> 1
        :failed -> 2
        :completed -> 3
        :cancelled -> 4
      end

    ts =
      case view.inserted_at || view.started_at do
        %DateTime{} = dt -> -DateTime.to_unix(dt, :microsecond)
        _ -> 0
      end

    {rank, ts, view.title}
  end

  ## Field coercion helpers

  defp field(%_{} = struct, key), do: Map.get(struct, key)

  defp field(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, val} -> val
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp field(_, _), do: nil

  defp non_empty(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_empty(_), do: nil

  defp non_neg_int(n) when is_integer(n) and n >= 0, do: n
  defp non_neg_int(_), do: nil

  defp cast_run_status(s) when s in [:queued, :running, :completed, :failed, :cancelled], do: s
  defp cast_run_status(s) when is_binary(s), do: Map.get(@known_run_statuses, s, :queued)
  defp cast_run_status(_), do: :queued

  defp cast_step_status(s) when s in [:pending, :running, :completed, :failed, :cancelled], do: s
  defp cast_step_status(s) when is_binary(s), do: Map.get(@known_step_statuses, s, :pending)
  defp cast_step_status(_), do: :pending

  defp cast_mode(m) when m in [:sequential, :parallel, :fan_out_join], do: m
  defp cast_mode(m) when is_binary(m), do: Map.get(@known_modes, m, :fan_out_join)
  defp cast_mode(_), do: :fan_out_join

  defp cast_domain(d) when d in [:work, :personal], do: d
  defp cast_domain(d) when is_binary(d), do: Map.get(@known_domains, d)
  defp cast_domain(_), do: nil

  defp cast_harness(h) when h in [:claude, :codex, :antigravity, :grok], do: h

  defp cast_harness(h) when is_binary(h) do
    Map.get(@known_harnesses, String.downcase(String.trim(h)))
  end

  defp cast_harness(_), do: nil

  defp parse_dt(%DateTime{} = dt), do: dt

  defp parse_dt(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_dt(_), do: nil

  defp sanitize_id(s) do
    s
    |> to_string()
    |> String.replace(~r/[^a-zA-Z0-9_-]+/, "-")
    |> String.trim("-")
    |> case do
      "" -> "flow"
      clean -> clean
    end
  end
end
