defmodule OnticWeb.Components.FlowComponents do
  @moduledoc """
  Visual multi-stage `Ontic.Flows` pipeline components across Inspector
  Work and `/workers` (`#workers-flows`).

  Modeled on `PrComponents.mini_flow_svg/1` and `PrComponents.pr_pipeline/1`:
  pure `var(--o-*)` SVG strokes and fills, zero literal colors, `aria-hidden`
  decorative SVGs inside accessible controls, and already-registered
  `Ontic.Look.Pairs` text/surface pairs.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.Stamp
  alias OnticWeb.{FlowView, ThreadComponents}

  ## 1. Compact Branching Mini-SVG

  @doc """
  Pure-token inline SVG showing a flow's stage structure: origin anchor (`●`)
  fanning via Bezier curves into parallel step pills (`◌` running/pending, `✓`
  done in `live-ink`/`live-wash`, `×` failed in `stuck-ink`/`stuck-wash`),
  converging into join stages and ending at the completion gate.
  """
  attr :flow, :any, required: true
  attr :class, :any, default: nil

  def flow_mini_svg(assigns) do
    view = FlowView.ensure(assigns.flow)
    assigns = assign(assigns, mini: view.mini, view: view)

    ~H"""
    <svg
      data-flow-mini-svg
      data-flow-status={@view.status}
      class={["block h-auto max-w-full shrink overflow-visible select-none tabular-nums", @class]}
      width={@mini.width}
      height={@mini.height}
      viewBox={"0 0 #{@mini.width} #{@mini.height}"}
      aria-hidden="true"
    >
      <%!-- Stage fan-out and fan-in Bezier curves --%>
      <%= for col <- @mini.columns do %>
        <%= for lane <- col.curves_order do %>
          <path
            d={lane.fork_path}
            fill="none"
            stroke={lane.stroke}
            stroke-width="1.5"
            stroke-linecap="round"
            stroke-dasharray={lane.dash}
          />
          <path
            d={lane.conv_path}
            fill="none"
            stroke={lane.stroke}
            stroke-width="1.5"
            stroke-linecap="round"
            stroke-dasharray={lane.dash}
          />
        <% end %>
      <% end %>

      <%!-- Origin anchor --%>
      <circle
        :if={@mini.origin_hollow?}
        cx={@mini.x_origin}
        cy={@mini.main_y}
        r="3.6"
        fill="var(--o-raised)"
        stroke="var(--o-graphite)"
        stroke-width="1.5"
      />
      <circle
        :if={!@mini.origin_hollow?}
        cx={@mini.x_origin}
        cy={@mini.main_y}
        r="3.6"
        fill="var(--o-ink)"
      />

      <%!-- Stage step pills and inter-stage join anchors --%>
      <%= for col <- @mini.columns do %>
        <g :for={lane <- col.lanes} data-flow-lane={lane.kind}>
          <rect
            x={col.x_pill_l}
            y={lane.pill_y}
            width={col.pill_w}
            height={col.pill_h}
            rx={div(col.pill_h, 2)}
            fill={lane.fill}
            stroke={lane.pill_stroke}
            stroke-opacity={lane.pill_stroke_op}
            stroke-width="1"
          />
          <.mini_step_glyph kind={lane.kind} gx={col.x_pill_l + 9} gy={lane.y} />
          <foreignObject
            x={col.x_pill_l + 17}
            y={lane.pill_y}
            width={col.pill_w - 22}
            height={col.pill_h}
            font-size="10"
            font-weight="600"
            color={lane.text_color}
          >
            <div class="grid h-full items-center font-sans">
              <span class="min-w-0 truncate leading-caption">{lane.label}</span>
            </div>
          </foreignObject>
          <title>{lane.label}</title>
        </g>

        <circle
          :if={col.join_dot?}
          cx={col.x_end}
          cy={@mini.main_y}
          r="2.6"
          fill="var(--o-raised)"
          stroke={col.join_stroke}
          stroke-width="1.4"
        />
      <% end %>

      <%!-- Completion gate node + micro label --%>
      <g data-flow-gate={@mini.gate_state}>
        <.gate_glyph state={@mini.gate_state} cx={@mini.x_gate} cy={@mini.main_y} />
        <text
          x={@mini.x_gate}
          y={@mini.gate_label_y}
          font-size="10"
          font-weight="540"
          fill="var(--o-graphite)"
          text-anchor="middle"
          class="font-sans"
        >
          {@mini.gate_label}
        </text>
      </g>
    </svg>
    """
  end

  attr :kind, :atom, required: true
  attr :gx, :integer, required: true
  attr :gy, :integer, required: true

  defp mini_step_glyph(%{kind: :completed} = assigns) do
    ~H"""
    <path
      d={"M #{@gx - 2.8},#{@gy + 0.3} L #{@gx - 0.8},#{@gy + 2.4} L #{@gx + 3.0},#{@gy - 2.2}"}
      fill="none"
      stroke="var(--o-live-ink)"
      stroke-width="1.5"
      stroke-linecap="round"
      stroke-linejoin="round"
    />
    """
  end

  defp mini_step_glyph(%{kind: :failed} = assigns) do
    ~H"""
    <path
      d={"M #{@gx - 2.4},#{@gy - 2.4} L #{@gx + 2.4},#{@gy + 2.4} M #{@gx + 2.4},#{@gy - 2.4} L #{@gx - 2.4},#{@gy + 2.4}"}
      fill="none"
      stroke="var(--o-stuck-ink)"
      stroke-width="1.5"
      stroke-linecap="round"
    />
    """
  end

  defp mini_step_glyph(%{kind: :running} = assigns) do
    ~H"""
    <circle cx={@gx} cy={@gy} r="3" fill="none" stroke="var(--o-live-ink)" stroke-width="1.5" />
    """
  end

  defp mini_step_glyph(%{kind: :cancelled} = assigns) do
    ~H"""
    <line
      x1={@gx - 2.4}
      y1={@gy}
      x2={@gx + 2.4}
      y2={@gy}
      stroke="var(--o-graphite)"
      stroke-width="1.5"
      stroke-linecap="round"
    />
    """
  end

  defp mini_step_glyph(assigns) do
    ~H"""
    <circle cx={@gx} cy={@gy} r="2.8" fill="none" stroke="var(--o-graphite)" stroke-width="1.4" />
    """
  end

  attr :state, :atom, required: true
  attr :cx, :integer, required: true
  attr :cy, :integer, required: true

  defp gate_glyph(%{state: :completed} = assigns) do
    ~H"""
    <circle
      cx={@cx}
      cy={@cy}
      r="7.8"
      fill="var(--o-live-wash)"
      stroke="var(--o-live-ink)"
      stroke-width="1.5"
    />
    <path
      d={"M #{@cx - 3.0},#{@cy + 0.3} L #{@cx - 0.8},#{@cy + 2.5} L #{@cx + 3.2},#{@cy - 2.3}"}
      fill="none"
      stroke="var(--o-live-ink)"
      stroke-width="1.6"
      stroke-linecap="round"
      stroke-linejoin="round"
    />
    """
  end

  defp gate_glyph(%{state: :failed} = assigns) do
    ~H"""
    <circle
      cx={@cx}
      cy={@cy}
      r="7.8"
      fill="var(--o-stuck-wash)"
      stroke="var(--o-stuck-ink)"
      stroke-width="1.5"
    />
    <path
      d={"M #{@cx - 2.6},#{@cy - 2.6} L #{@cx + 2.6},#{@cy + 2.6} M #{@cx + 2.6},#{@cy - 2.6} L #{@cx - 2.6},#{@cy + 2.6}"}
      fill="none"
      stroke="var(--o-stuck-ink)"
      stroke-width="1.6"
      stroke-linecap="round"
    />
    """
  end

  defp gate_glyph(%{state: :cancelled} = assigns) do
    ~H"""
    <circle
      cx={@cx}
      cy={@cy}
      r="7.4"
      fill="var(--o-raised)"
      stroke="var(--o-edge)"
      stroke-width="1.4"
    />
    <line
      x1={@cx - 2.6}
      y1={@cy}
      x2={@cx + 2.6}
      y2={@cy}
      stroke="var(--o-graphite)"
      stroke-width="1.5"
      stroke-linecap="round"
    />
    """
  end

  defp gate_glyph(%{state: :running} = assigns) do
    ~H"""
    <circle
      cx={@cx}
      cy={@cy}
      r="7.4"
      fill="var(--o-raised)"
      stroke="var(--o-live-ink)"
      stroke-width="1.5"
      stroke-dasharray="3 2"
    />
    <circle cx={@cx} cy={@cy} r="2.2" fill="var(--o-live-ink)" />
    """
  end

  defp gate_glyph(assigns) do
    ~H"""
    <circle
      cx={@cx}
      cy={@cy}
      r="7.4"
      fill="var(--o-raised)"
      stroke="var(--o-edge)"
      stroke-width="1.4"
    />
    """
  end

  ## 2. Expanded Vertical Multi-Stage DAG Pipeline

  @doc """
  Expanded vertical stage DAG with responsive left fan-out / right fan-in SVG
  rails and a zero-drift 3-piece converge bridge between stages. Each step
  displays its name, role, `<.harness_mark>`, attempt count, elapsed clock or
  duration, `<.lamp variant={:text}>`, what it is for, what it does now or
  what it found in one or two lines, click-to-expand secret-screened output,
  helper thread link, and 1-click `Cancel flow` on active runs. A failed step
  says why first, in a `<.failure>` with Diagnose.
  """
  attr :id, :string, required: true
  attr :flow, :any, required: true
  attr :on_cancel, :string, default: "cancel_flow"
  attr :cancelling?, :boolean, default: false, doc: "its machine did not answer yet"
  attr :page, :string, default: "/workers"
  attr :compact, :boolean, default: false
  attr :show_header, :boolean, default: true
  attr :class, :any, default: nil

  def flow_stage_pipeline(assigns) do
    view = FlowView.ensure(assigns.flow)
    assigns = assign(assigns, view: view)

    ~H"""
    <div
      id={@id}
      data-flow-pipeline={@view.id}
      data-flow-status={@view.status}
      aria-label={"Flow pipeline for #{@view.title}"}
      class={[
        "flex min-w-0 max-w-full flex-col overflow-hidden rounded-xl border border-line bg-canvas px-3 py-3",
        @class
      ]}
    >
      <%!-- Origin header --%>
      <div :if={@show_header} class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 pb-2">
        <span class="inline-flex size-4 shrink-0 items-center justify-center" aria-hidden="true">
          <span class={[
            "size-2.5 rounded-round",
            if(@view.active?, do: "o-live-dot bg-live shadow-glow-live", else: "bg-ink")
          ]} />
        </span>
        <span class="line-clamp-2 min-w-0 flex-1 text-body-sm font-semibold text-ink wrap-anywhere">
          {@view.title}
        </span>
        <.lamp kind={@view.lamp.kind} variant={:text} class="shrink-0">
          {@view.lamp.words}
        </.lamp>
      </div>

      <div
        :if={@show_header}
        class="flex min-w-0 flex-wrap items-center justify-between gap-2 border-b border-line pb-2 text-caption text-graphite tabular-nums"
      >
        <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5">
          <span>{@view.mode_label}</span>
          <span aria-hidden="true">·</span>
          <span>{@view.stage_summary}</span>
          <span :if={@view.elapsed_since} aria-hidden="true">·</span>
          <ThreadComponents.clock
            :if={@view.elapsed_since}
            id={"#{@id}-clock"}
            since={@view.elapsed_since}
            class="font-semibold text-live-ink"
          />
          <span :if={@view.duration_words} aria-hidden="true">·</span>
          <span :if={@view.duration_words}>{@view.duration_words}</span>
        </div>
        <.cancel_button
          :if={@view.can_cancel? && @on_cancel}
          id={"#{@id}-cancel"}
          view={@view}
          cancelling?={@cancelling?}
          on_cancel={@on_cancel}
          size="xs"
        />
      </div>

      <p
        :if={@show_header && @view.goal}
        data-flow-goal
        class="line-clamp-2 min-w-0 pt-2 text-meta text-graphite wrap-anywhere"
      >
        {@view.goal}
      </p>

      <%!-- Stages with responsive fan-out/fan-in SVG rails --%>
      <div class="grid min-w-0 grid-cols-1 pt-2">
        <%= for {stage, stage_pos} <- Enum.with_index(@view.stages) do %>
          <% last_stage? = stage_pos == length(@view.stages) - 1 %>
          <div
            data-flow-stage={stage.index}
            data-stage-status={stage.status}
            class="grid min-w-0 grid-cols-1"
          >
            <%!-- Stage label on the left spine --%>
            <div class="relative flex min-h-6 min-w-0 items-center pl-7">
              <svg
                class="pointer-events-none absolute inset-y-0 left-0 block h-full w-7"
                width="28"
                aria-hidden="true"
              >
                <line
                  :if={stage_pos > 0}
                  x1="12"
                  y1="0"
                  x2="12"
                  y2="100%"
                  stroke={stage.bridge_stroke}
                  stroke-width="1.5"
                  stroke-dasharray={stage.bridge_dash}
                />
                <line
                  :if={stage_pos == 0}
                  x1="12"
                  y1="12"
                  x2="12"
                  y2="100%"
                  stroke={stage.bridge_stroke}
                  stroke-width="1.5"
                  stroke-dasharray={stage.bridge_dash}
                />
                <circle
                  cx="12"
                  cy="12"
                  r="3.2"
                  fill={if stage_pos == 0, do: "var(--o-ink)", else: "var(--o-raised)"}
                  stroke={stage.bridge_stroke}
                  stroke-width="1.5"
                />
              </svg>
              <span class="truncate text-caption font-semibold text-graphite">
                {stage.label}
              </span>
            </div>

            <%!-- Step rows inside stage --%>
            <div class="grid min-w-0 grid-cols-1">
              <.pipeline_step_row
                :for={{step, idx} <- Enum.with_index(stage.steps)}
                id={"#{@id}-step-#{step.dom_id}"}
                flow={@view}
                step={step}
                parallel?={stage.parallel?}
                first?={idx == 0}
                last?={idx == length(stage.steps) - 1}
                stage_stroke={stage.bridge_stroke}
                stage_dash={stage.bridge_dash}
                compact={@compact}
                page={@page}
              />
            </div>

            <%!-- Zero-drift 3-piece converge bridge for parallel stages --%>
            <div
              :if={stage.parallel?}
              class="flex h-4.5 w-full items-stretch"
              aria-hidden="true"
            >
              <svg class="block h-4.5 w-7 shrink-0" width="28" height="18" viewBox="0 0 28 18">
                <path
                  d="M 28,9 Q 12,9 12,18"
                  fill="none"
                  stroke={stage.bridge_stroke}
                  stroke-width="1.5"
                  stroke-linecap="round"
                  stroke-dasharray={stage.bridge_dash}
                />
              </svg>
              <div class="flex min-w-0 flex-1 items-center">
                <span class={[
                  "w-full",
                  if(stage.bridge_dashed?, do: "border-t-[1.5px] border-dashed", else: "h-[1.5px]"),
                  bridge_color(stage.status, stage.bridge_dashed?)
                ]} />
              </div>
              <svg class="block h-4.5 w-5.5 shrink-0" width="22" height="18" viewBox="0 0 22 18">
                <path
                  d="M 14,0 Q 14,9 0,9"
                  fill="none"
                  stroke={stage.bridge_stroke}
                  stroke-width="1.5"
                  stroke-linecap="round"
                  stroke-dasharray={stage.bridge_dash}
                />
              </svg>
            </div>

            <%!-- Straight connector between single-step stages --%>
            <div
              :if={!stage.parallel? && !last_stage?}
              class="flex h-3 w-full items-stretch"
              aria-hidden="true"
            >
              <svg class="block h-3 w-7 shrink-0" width="28" height="12" viewBox="0 0 28 12">
                <line
                  x1="12"
                  y1="0"
                  x2="12"
                  y2="12"
                  stroke={stage.bridge_stroke}
                  stroke-width="1.5"
                  stroke-dasharray={stage.bridge_dash}
                />
              </svg>
            </div>
          </div>
        <% end %>

        <%!-- Completion gate row --%>
        <div
          data-flow-pipeline-gate={@view.mini.gate_state}
          class="relative flex min-h-8 w-full items-center pl-7"
        >
          <svg
            class="pointer-events-none absolute inset-y-0 left-0 block h-full w-7"
            width="28"
            aria-hidden="true"
          >
            <line
              x1="12"
              y1="0"
              x2="12"
              y2="8"
              stroke={gate_spine_stroke(@view.status)}
              stroke-width="1.5"
              stroke-dasharray={if @view.active?, do: "3.5 2.5"}
            />
            <.gate_glyph state={@view.mini.gate_state} cx={12} cy={16} />
          </svg>
          <div class="grid min-w-0 flex-1 grid-cols-1 gap-0.5 pt-1 pl-0.5">
            <div class="flex min-w-0 flex-wrap items-baseline justify-between gap-2 text-caption">
              <span class="font-semibold text-ink">{gate_heading(@view.status)}</span>
              <span class="text-graphite tabular-nums">
                {@view.counts.completed}/{@view.counts.total} steps done
              </span>
            </div>
            <%!-- A failed step says why in its own box --%>
            <p
              :if={@view.outcome && @view.status != :failed}
              data-flow-outcome
              class="line-clamp-2 min-w-0 text-body-sm text-ink wrap-anywhere"
            >
              {@view.outcome}
            </p>
          </div>
        </div>
      </div>

      <%!-- Run-level failure with Diagnose --%>
      <.failure
        :if={
          @view.status == :failed && @view.error &&
            !Enum.any?(@view.steps, &(&1.status == :failed && &1.error))
        }
        id={"#{@id}-run-failure"}
        failure={FlowView.run_failure(@view, @page)}
        class="mt-2.5"
      >
        {@view.error}
      </.failure>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :flow, :map, required: true
  attr :step, :map, required: true
  attr :parallel?, :boolean, required: true
  attr :first?, :boolean, required: true
  attr :last?, :boolean, required: true
  attr :stage_stroke, :string, required: true
  attr :stage_dash, :string, default: nil
  attr :compact, :boolean, default: false
  attr :page, :string, required: true

  defp pipeline_step_row(assigns) do
    output_id = assigns.id <> "-output"
    %{output: output, error: error, reason: reason} = assigns.step

    {what, full} =
      cond do
        output -> {"output", output}
        reason && String.length(error) > String.length(reason) -> {"error", error}
        true -> {nil, nil}
      end

    assigns = assign(assigns, output_id: output_id, what: what, full: full)

    ~H"""
    <div
      id={@id}
      data-flow-step={@step.name}
      data-step-status={@step.status}
      class={[
        "relative flex w-full min-w-0 pl-7",
        @parallel? && "pr-5.5"
      ]}
    >
      <%!-- Left fan-out SVG rail (stretches seamlessly when step output expands) --%>
      <svg
        class="pointer-events-none absolute inset-y-0 left-0 block h-full w-7"
        width="28"
        aria-hidden="true"
      >
        <line
          :if={!@last?}
          x1="12"
          y1="0"
          x2="12"
          y2="100%"
          stroke={@stage_stroke}
          stroke-width="1.5"
          stroke-dasharray={@stage_dash}
        />
        <line
          :if={@last?}
          x1="12"
          y1="0"
          x2="12"
          y2="10"
          stroke={@step.stroke}
          stroke-width="1.5"
          stroke-dasharray={@step.dash}
        />
        <path
          d="M 12,8 C 12,18 16,18 28,18"
          fill="none"
          stroke={@step.stroke}
          stroke-width="1.5"
          stroke-linecap="round"
          stroke-dasharray={@step.dash}
        />
      </svg>

      <%!-- Right fan-in collector SVG rail for parallel stages --%>
      <svg
        :if={@parallel?}
        class="pointer-events-none absolute inset-y-0 right-0 block h-full w-5.5"
        width="22"
        aria-hidden="true"
      >
        <line
          :if={!@first?}
          x1="14"
          y1="0"
          x2="14"
          y2="100%"
          stroke={@stage_stroke}
          stroke-width="1.5"
          stroke-dasharray={@stage_dash}
        />
        <line
          :if={@first?}
          x1="14"
          y1="26"
          x2="14"
          y2="100%"
          stroke={@stage_stroke}
          stroke-width="1.5"
          stroke-dasharray={@stage_dash}
        />
        <path
          d="M 0,18 C 10,18 14,18 14,28"
          fill="none"
          stroke={@step.stroke}
          stroke-width="1.5"
          stroke-linecap="round"
          stroke-dasharray={@step.dash}
        />
      </svg>

      <%!-- Step content box --%>
      <div class={[
        "my-1 grid min-w-0 flex-1 grid-cols-1 gap-1.5 rounded-md border px-2.5 py-2",
        step_box_classes(@step.status)
      ]}>
        <div class="flex min-w-0 flex-wrap items-center gap-x-1.5 gap-y-0.5 text-caption">
          <.step_status_icon status={@step[:icon] || @step.status} />
          <span class="min-w-0 truncate text-body-sm font-semibold text-ink">{@step.name}</span>
          <span :if={@step.role} class="truncate text-graphite">· {@step.role}</span>
          <.harness_mark :if={@step.harness} harness={@step.harness} class="size-3.5 shrink-0" />
          <span
            :if={@step.attempt > 1 || (@step.status == :failed && @step.attempt > 0)}
            class="shrink-0 text-graphite tabular-nums"
          >
            Attempt {@step.attempt}/{@step.max_attempts}
          </span>
          <span class="ml-auto flex shrink-0 items-center gap-1.5">
            <ThreadComponents.clock
              :if={@step.elapsed_since}
              id={"#{@id}-clock"}
              since={@step.elapsed_since}
              class="font-semibold text-live-ink"
            />
            <span :if={@step.duration_words} class="text-graphite tabular-nums">
              {@step.duration_words}
            </span>
            <.lamp kind={@step.lamp_kind} variant={:text}>
              {@step.lamp_words}
            </.lamp>
          </span>
        </div>

        <.failure
          :if={@step.status == :failed && @step.error}
          id={"#{@id}-failure"}
          failure={FlowView.step_failure(@flow, @step, @page)}
        >
          <span data-flow-reason>{@step.reason}</span>
        </.failure>

        <p
          :if={@step.goal}
          data-flow-goal
          class="line-clamp-2 min-w-0 text-meta text-graphite wrap-anywhere"
        >
          {@step.goal}
        </p>

        <%!-- One line from pending to running, so a tick never moves the card --%>
        <p
          :if={line = step_line(@step)}
          data-flow-activity
          class={["min-w-0 truncate text-body-sm tabular-nums", step_line_ink(@step.status)]}
        >
          {line}
        </p>

        <p
          :if={@step.takeaway}
          data-flow-takeaway
          class="line-clamp-2 min-w-0 text-body-sm text-ink wrap-anywhere"
        >
          {@step.takeaway}
        </p>

        <div
          :if={@full || @step.helper_path}
          class="-ml-2 flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1"
        >
          <.disclosure_button
            :if={@full}
            id={"#{@id}-output-toggle"}
            controls={@output_id}
            show={"Show full #{@what}"}
            hide={"Hide #{@what}"}
            display="block"
          />
          <.button
            :if={@step.helper_path}
            id={"#{@id}-thread"}
            size="xs"
            intent={:tertiary}
            navigate={@step.helper_path}
          >
            Open thread
          </.button>
        </div>

        <div
          :if={@full}
          id={@output_id}
          class="hidden max-h-56 min-w-0 overflow-y-auto rounded-md bg-well px-2.5 py-2 text-body-sm whitespace-pre-wrap break-words text-ink"
          phx-no-format
        >{@full}</div>
      </div>
    </div>
    """
  end

  defp step_line(%{status: :running, activity: activity}), do: activity
  defp step_line(%{status: :pending, stage_index: 0}), do: "Not started yet"
  defp step_line(%{status: :pending, stage_index: n}), do: "Waits for stage #{n}"
  defp step_line(_step), do: nil

  defp step_line_ink(:running), do: "text-ink"
  defp step_line_ink(_pending), do: "text-graphite"

  attr :status, :atom, required: true

  defp step_status_icon(%{status: :completed} = assigns) do
    ~H"""
    <.icon name="hero-check-micro" class="size-3.5 shrink-0 text-live-ink" />
    """
  end

  defp step_status_icon(%{status: :failed} = assigns) do
    ~H"""
    <.icon name="hero-x-mark-micro" class="size-3.5 shrink-0 text-stuck-ink" />
    """
  end

  defp step_status_icon(%{status: :running} = assigns) do
    ~H"""
    <span class="inline-flex size-3.5 shrink-0 items-center justify-center" aria-hidden="true">
      <span class="o-live-dot size-2 rounded-round bg-live shadow-glow-live" />
    </span>
    """
  end

  defp step_status_icon(%{status: :cancelled} = assigns) do
    ~H"""
    <.icon name="hero-minus-micro" class="size-3.5 shrink-0 text-graphite" />
    """
  end

  defp step_status_icon(assigns) do
    ~H"""
    <span class="inline-flex size-3.5 shrink-0 items-center justify-center" aria-hidden="true">
      <span class="size-2 rounded-round border-[1.5px] border-graphite" />
    </span>
    """
  end

  defp step_box_classes(:completed), do: "border-live-ink/35 bg-live-wash"
  defp step_box_classes(:failed), do: "border-stuck-ink/35 bg-stuck-wash"
  defp step_box_classes(:running), do: "border-edge bg-raised"
  defp step_box_classes(_), do: "border-line bg-raised"

  defp bridge_color(:failed, false), do: "bg-stuck-ink"
  defp bridge_color(:completed, false), do: "bg-live-ink"
  defp bridge_color(:running, true), do: "border-live-ink"
  defp bridge_color(_, true), do: "border-edge"
  defp bridge_color(_, false), do: "bg-line-strong"

  defp gate_spine_stroke(:completed), do: "var(--o-live-ink)"
  defp gate_spine_stroke(:failed), do: "var(--o-stuck-ink)"
  defp gate_spine_stroke(:running), do: "var(--o-live-ink)"
  defp gate_spine_stroke(_), do: "var(--o-edge)"

  defp gate_heading(:completed), do: "Flow completed"
  defp gate_heading(:failed), do: "Flow failed"
  defp gate_heading(:cancelled), do: "Flow cancelled"
  defp gate_heading(:running), do: "In progress"
  defp gate_heading(_), do: "Queued"

  ## 3. Flow Card (for /workers orchestration section & Inspector Work)

  @doc """
  Full flow orchestration card showing title, project/machine/domain tags,
  status lamp, elapsed clock, what the flow is for, what it does now or how it
  ended while folded, interactive `flow_mini_svg/1` trigger, 1-click
  `Cancel flow`, and expandable inline `flow_stage_pipeline/1`.
  """
  attr :id, :string, required: true
  attr :flow, :any, required: true
  attr :expanded, :boolean, default: false
  attr :show_domain, :boolean, default: true
  attr :on_toggle, :string, default: nil
  attr :on_open, :string, default: nil
  attr :on_cancel, :string, default: "cancel_flow"
  attr :cancelling?, :boolean, default: false, doc: "its machine did not answer yet"
  attr :page, :string, default: "/workers"
  attr :now, :any, default: nil

  def flow_card(assigns) do
    view = FlowView.ensure(assigns.flow, now: assigns.now || DateTime.utc_now())
    pipeline_id = assigns.id <> "-pipeline"
    toggle_id = assigns.id <> "-toggle"

    client_toggle =
      JS.toggle(to: "#" <> pipeline_id, display: "block")
      |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "#" <> toggle_id)

    assigns =
      assign(assigns,
        view: view,
        pipeline_id: pipeline_id,
        toggle_id: toggle_id,
        client_toggle: client_toggle
      )

    ~H"""
    <article
      id={@id}
      data-flow-card={@view.id}
      data-flow-status={@view.status}
      class={[
        "relative grid min-w-0 grid-cols-1 gap-2.5 overflow-hidden rounded-lg border bg-raised px-4 py-3.5 transition-shadow duration-(--o-dur-fast)",
        if(@view.status == :failed,
          do: "border-line-strong shadow-raise",
          else: "border-line shadow-hairline"
        )
      ]}
    >
      <div
        :if={@view.status == :running}
        aria-hidden="true"
        class="absolute inset-x-0 top-0 h-0.5 animate-pulse bg-live"
      />

      <div class="grid min-w-0 grid-cols-1 gap-3 desk:flex desk:items-start desk:justify-between">
        <div class="grid min-w-0 flex-1 grid-cols-1 gap-1">
          <div class="flex min-w-0 items-start justify-between gap-2">
            <h3 class="line-clamp-2 min-w-0 flex-1 text-body font-semibold text-ink wrap-anywhere">
              {@view.title}
            </h3>
            <span class="grid shrink-0 justify-items-end">
              <.lamp kind={@view.lamp.kind} variant={:text} class="col-start-1 row-start-1">
                {@view.lamp.words}
              </.lamp>
              <%!-- The word it was drawn with keeps its room, so the title wraps as it did --%>
              <span
                :if={@view[:drawn]}
                aria-hidden="true"
                class="invisible col-start-1 row-start-1"
              >
                <.lamp kind={@view.drawn.lamp.kind} variant={:text}>{@view.drawn.lamp.words}</.lamp>
              </span>
            </span>
          </div>

          <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-caption text-graphite tabular-nums">
            <span>{@view.mode_label}</span>
            <span aria-hidden="true">·</span>
            <span>{@view.stage_summary}</span>
            <span :if={@view.project_name} aria-hidden="true">·</span>
            <.link
              :if={@view.project_slug && !@view.remote?}
              navigate={"/projects/" <> @view.project_slug}
              class="truncate font-medium text-ink-2 hover:text-ink hover:underline"
            >
              {@view.project_name}
            </.link>
            <span :if={@view.project_name && @view.remote?} class="truncate">
              {@view.project_name}
            </span>
            <.instance_tag :if={@view.remote?} name={@view.instance} />
            <.lamp :if={@view.down?} kind="quiet" variant={:text}>Offline</.lamp>
            <.domain_tag :if={@show_domain && @view.domain} domain={@view.domain} />
            <span :if={@view.elapsed_since} aria-hidden="true">·</span>
            <ThreadComponents.clock
              :if={@view.elapsed_since}
              id={"#{@id}-clock"}
              since={@view.elapsed_since}
              class="font-semibold text-live-ink"
            />
            <span :if={@view.duration_words} aria-hidden="true">·</span>
            <span :if={@view.duration_words}>{@view.duration_words}</span>
            <span :if={!@view.active? && @view.finished_at} aria-hidden="true">·</span>
            <span :if={!@view.active? && @view.finished_at}>
              {Stamp.stamp(@view.finished_at, @view.now)}
            </span>
          </div>

          <p
            :if={@view.status == :failed && @view.outcome && !@expanded}
            id={"#{@id}-outcome"}
            data-flow-outcome
            class="line-clamp-2 min-w-0 text-body-sm text-stuck-ink wrap-anywhere"
          >
            {@view.outcome}
          </p>
          <p
            :if={@view.goal}
            id={"#{@id}-goal"}
            data-flow-goal
            class="line-clamp-2 min-w-0 text-meta text-graphite wrap-anywhere"
          >
            {@view.goal}
          </p>
          <%!-- One line for as long as the flow runs, so a tick never moves the card --%>
          <p
            :if={@view.now_line && !@expanded}
            id={"#{@id}-now"}
            data-flow-now
            class="flex min-w-0 gap-1.5 text-body-sm text-ink tabular-nums"
          >
            <%!-- A narrow screen cuts the step's name, never what it does --%>
            <span :if={@view.now_line.step} class="min-w-0 truncate font-semibold">
              {@view.now_line.step}
            </span>
            <span class="max-w-3/4 shrink-0 truncate">{@view.now_line.doing}</span>
          </p>
          <p
            :if={@view.status != :failed && @view.outcome && !@expanded}
            id={"#{@id}-outcome"}
            data-flow-outcome
            class="line-clamp-2 min-w-0 text-body-sm text-ink wrap-anywhere"
          >
            {@view.outcome}
          </p>
        </div>

        <%!-- Clickable branching mini-SVG pipeline --%>
        <div class="flex min-w-0 shrink-0 items-center gap-2">
          <button
            id={@toggle_id}
            type="button"
            aria-label={@view.mini.aria_label}
            aria-expanded={to_string(@expanded)}
            aria-controls={@pipeline_id}
            phx-click={@on_toggle || @on_open || @client_toggle}
            phx-value-id={@view.run_id}
            class="group inline-flex min-w-0 max-w-full cursor-pointer items-center gap-1.5 rounded-md px-2 py-1 text-start transition-colors duration-(--o-dur-fast) hover:bg-hover focus-visible:outline-2 focus-visible:outline-focus max-desk:min-h-(--o-hit)"
          >
            <.flow_mini_svg flow={@view} />
            <.icon
              name={if @expanded, do: "hero-chevron-down-micro", else: "hero-chevron-right-micro"}
              class="size-3.5 shrink-0 text-icon group-hover:text-ink"
            />
          </button>
        </div>
      </div>

      <%!-- Card actions --%>
      <div class="flex min-w-0 flex-wrap items-center gap-2">
        <.button
          :if={@view.parent_path}
          id={"#{@id}-thread"}
          size="xs"
          intent={:secondary}
          navigate={@view.parent_path}
        >
          Open thread
        </.button>
        <.button
          :if={@on_open}
          id={"#{@id}-inspect"}
          type="button"
          size="xs"
          intent={:tertiary}
          phx-click={@on_open}
          phx-value-id={@view.run_id}
        >
          Inspect stages
        </.button>
        <.cancel_button
          :if={(@view.can_cancel? || @view[:drawn][:can_cancel?]) && @on_cancel}
          id={"#{@id}-cancel"}
          view={@view}
          cancelling?={@cancelling?}
          on_cancel={@on_cancel}
          size="xs"
        />
      </div>

      <%!-- Expandable vertical stage DAG --%>
      <div id={@pipeline_id} class={if @expanded, do: "block min-w-0", else: "hidden min-w-0"}>
        <.flow_stage_pipeline
          id={"#{@id}-dag"}
          flow={@view}
          on_cancel={@on_cancel}
          cancelling?={@cancelling?}
          show_header={false}
          page={@page}
        />
      </div>
    </article>
    """
  end

  ## 4. Flow Detail Drawer (360px overlay, zero layout shift)

  @doc """
  360 px `<.sheet desk={:drawer}>` presenting one selected flow's full
  `flow_stage_pipeline/1` over the page without shifting content.
  """
  attr :flow, :any, required: true
  attr :close, :any, default: "close_flow_drawer"
  attr :on_cancel, :string, default: "cancel_flow"
  attr :page, :string, default: "/workers"

  def flow_drawer(assigns) do
    view = FlowView.ensure(assigns.flow)
    assigns = assign(assigns, view: view)

    ~H"""
    <.sheet
      id="flow-drawer"
      desk={:drawer}
      pad={false}
      detents={[:large]}
      close={@close}
      role="dialog"
      aria-label={"Flow details: #{@view.title}"}
    >
      <header class="flex shrink-0 items-center justify-between gap-2 border-b border-line px-4 py-2.5">
        <div class="min-w-0 flex-1">
          <h2
            id="flow-drawer-title"
            class="line-clamp-2 text-body font-semibold text-ink wrap-anywhere"
          >
            {@view.title}
          </h2>
          <p class="truncate text-caption text-graphite tabular-nums">
            {@view.mode_label} · {@view.stage_summary}
          </p>
        </div>
        <.icon_button id="flow-drawer-close" label="Close" icon="hero-x-mark" phx-click={@close} />
      </header>
      <div class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto px-4 py-3 pb-safe-sheet">
        <.flow_stage_pipeline
          id={"flow-drawer-pipeline-" <> @view.id}
          flow={@view}
          on_cancel={@on_cancel}
          compact={true}
          page={@page}
        />
      </div>
      <footer
        :if={@view.parent_path || @view.can_cancel?}
        class="flex shrink-0 flex-wrap items-center justify-between gap-2 border-t border-line bg-raised px-4 py-2.5 pb-safe-sheet desk:pb-2.5"
      >
        <.button
          :if={@view.parent_path}
          id="flow-drawer-open-thread"
          size="sm"
          intent={:secondary}
          navigate={@view.parent_path}
        >
          Open thread
        </.button>
        <.cancel_button
          :if={@view.can_cancel? && @on_cancel}
          id="flow-drawer-cancel"
          view={@view}
          on_cancel={@on_cancel}
          size="sm"
        />
      </footer>
    </.sheet>
    """
  end

  attr :id, :string, required: true
  attr :view, :map, required: true
  attr :on_cancel, :string, required: true
  attr :size, :string, required: true
  attr :cancelling?, :boolean, default: false

  defp cancel_button(assigns) do
    ~H"""
    <.button
      id={@id}
      type="button"
      size={@size}
      intent={:tertiary}
      disabled={@cancelling? or !@view.can_cancel?}
      phx-click={@on_cancel}
      phx-value-id={@view.run_id}
      phx-value-instance={@view.instance}
    >
      <.spinner :if={@cancelling?} size="sm" />
      {if @cancelling?, do: "Cancelling", else: "Cancel flow"}
    </.button>
    """
  end
end
