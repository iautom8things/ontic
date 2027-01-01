defmodule OnticWeb.Components.PrComponents do
  @moduledoc """
  Shared pull request watching components for `/prs`, Thread Inspector,
  inline thread receipts, Project Work (`#project-prs`), and Worker details.

  One PR, one quiet branching pipeline diagram (`check_strip/1` /
  `mini_flow_svg/1`), one path to its expanded pipeline and evidence
  (`pr_pipeline/1` / `check_details_body/1` / `pr_details_drawer/1`), and
  independent control of every target watching it (`watcher_row/1`).

  Every surface uses existing Ontic look tokens (`Ontic.Look.Pairs`) and shared
  primitives (`Controls`, `CoreComponents`, `Surfaces`, `ShellComponents`,
  `Marks`, `ObjectComponents`). Human-UI display fields in `watch.details`
  (`"title"`, `"head_ref"`, `"checks"`) are NEVER passed into Diagnose or any
  agent prompt.
  """
  use OnticWeb, :html

  import OnticWeb.AskSheet, only: [ask_button: 1]
  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1]

  alias Ontic.Stamp
  alias OnticWeb.{PrAge, PrWatchView}

  ## Branching Hairline Mini-Flowchart (replaces flat checkmark rows)

  @doc """
  Interactive branching hairline mini-flowchart button: commit anchor (`●`)
  fanning out ONLY into active check lanes (`×` failing, `◌` running, `✓`
  passing), optional non-blocking dashed advisory side-track below, converging
  into Review and Merge gates, with an optional faint dashed watch edge
  pointing straight into the watching agent column on desktop rows.

  The entire diagram is one tertiary interactive control with a full phone hit
  target; SVG primitives are decorative (`aria-hidden="true"`).
  """
  attr :id, :string, required: true
  attr :group, :map, required: true
  attr :on_open, :string, default: "open_details"
  attr :target, :any, default: nil
  attr :variant, :atom, default: :row, values: [:row, :project, :compact, :inline]
  attr :show_chevron, :boolean, default: false
  attr :class, :any, default: nil

  def check_strip(assigns) do
    show_watch_edge? = assigns.variant in [:row, :project]

    mini =
      assigns.group
      |> PrWatchView.mini_flow(show_watch_edge: show_watch_edge?)
      |> normalize_terminal_mini_flow(assigns.group)

    watch_edge_class =
      case assigns.variant do
        :row -> "hidden panel:inline"
        :project -> "hidden desk:inline"
        _ -> "hidden"
      end

    assigns =
      assign(assigns,
        mini: mini,
        watch_edge_class: watch_edge_class
      )

    ~H"""
    <button
      id={@id}
      type="button"
      data-check-strip
      aria-label={@mini.aria_label}
      phx-click={@on_open}
      phx-value-id={@group.id}
      phx-target={@target}
      class={[
        "group inline-flex min-w-0 cursor-pointer flex-col items-start gap-1 rounded-md text-start",
        "transition-colors duration-(--o-dur-fast) hover:bg-hover focus-visible:outline-2 focus-visible:outline-focus",
        "max-desk:min-h-(--o-hit)",
        if(@variant == :inline, do: "w-full px-1.5 py-1 -mx-1.5", else: "w-full px-2 py-1.5 -mx-2"),
        @class
      ]}
    >
      <span class="flex w-full min-w-0 items-center justify-between gap-1.5">
        <.mini_flow_svg mini={@mini} watch_edge_class={@watch_edge_class} />
        <.icon
          :if={@show_chevron || @variant in [:compact, :inline]}
          name="hero-chevron-right-micro"
          class="size-3.5 shrink-0 text-icon group-hover:text-ink"
        />
        <.icon
          :if={!@show_chevron && @variant == :row}
          name="hero-chevron-right-micro"
          class="size-3.5 shrink-0 text-icon panel:hidden"
        />
        <.icon
          :if={!@show_chevron && @variant == :project}
          name="hero-chevron-right-micro"
          class="size-3.5 shrink-0 text-icon desk:hidden"
        />
      </span>
      <span
        :if={@group.checks.words != ""}
        class="truncate pl-0.5 text-caption text-graphite tabular-nums group-hover:text-ink-2"
      >
        {@group.checks.words}
      </span>
    </button>
    """
  end

  @doc "Pure-token inline SVG for the branching hairline mini-flowchart."
  attr :mini, :map, required: true
  attr :watch_edge_class, :string, default: "hidden"

  def mini_flow_svg(assigns) do
    ~H"""
    <svg
      data-pr-flow-svg
      class="block h-auto max-w-full shrink overflow-visible select-none tabular-nums"
      width={@mini.width}
      height={@mini.height}
      viewBox={"0 0 #{@mini.width} #{@mini.height}"}
      aria-hidden="true"
    >
      <%!-- Optional non-blocking dashed advisory side-track (does NOT reconnect to Review/Merge) --%>
      <g :if={@mini.has_advisory?} data-flow-advisory>
        <path
          d={@mini.adv_path}
          fill="none"
          stroke="var(--o-edge)"
          stroke-width="1.25"
          stroke-dasharray="2.5 2.5"
          stroke-linecap="round"
        />
        <circle
          cx={@mini.x_pill_l + 2}
          cy={@mini.adv_y}
          r="2.4"
          fill="var(--o-raised)"
          stroke="var(--o-graphite)"
          stroke-width="1.3"
        />
        <text
          x={@mini.x_pill_l + 9}
          y={@mini.adv_y + 3.5}
          font-size="10.5"
          font-weight="520"
          fill="var(--o-graphite)"
          class="font-sans"
        >
          {@mini.adv_label}
        </text>
      </g>

      <%!-- Branch-out and converge Bezier curves (passing/running first, failing on top) --%>
      <%= for lane <- @mini.curves_order do %>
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

      <%!-- Review -> Merge connector --%>
      <line
        x1={@mini.x_rev + 9}
        y1={@mini.main_y}
        x2={@mini.x_mrg - 9}
        y2={@mini.main_y}
        stroke={@mini.rev_to_mrg_stroke}
        stroke-width="1.5"
        stroke-linecap="round"
        stroke-dasharray={@mini.rev_to_mrg_dash}
      />

      <%!-- Subtle dashed watch edge into watching agent column on desktop --%>
      <g :if={@mini.show_watch_edge?} data-flow-watch-edge class={@watch_edge_class}>
        <line
          x1={@mini.x_mrg + 12}
          y1={@mini.main_y}
          x2={@mini.width - 7}
          y2={@mini.main_y}
          stroke="var(--o-edge)"
          stroke-opacity="0.72"
          stroke-width="1.3"
          stroke-dasharray="3 3"
          stroke-linecap="round"
        />
        <path
          d={"M #{@mini.width - 11},#{@mini.main_y - 3.4} L #{@mini.width - 5.5},#{@mini.main_y} L #{@mini.width - 11},#{@mini.main_y + 3.4}"}
          fill="none"
          stroke="var(--o-edge)"
          stroke-opacity="0.88"
          stroke-width="1.35"
          stroke-linecap="round"
          stroke-linejoin="round"
        />
      </g>

      <%!-- Left commit anchor --%>
      <circle
        :if={@mini.draft_or_empty?}
        cx={@mini.x_commit}
        cy={@mini.main_y}
        r="3.8"
        fill="var(--o-raised)"
        stroke="var(--o-graphite)"
        stroke-width="1.5"
      />
      <circle
        :if={!@mini.draft_or_empty?}
        cx={@mini.x_commit}
        cy={@mini.main_y}
        r="3.8"
        fill="var(--o-ink)"
      />

      <%!-- Parallel check lane pills --%>
      <g :for={lane <- @mini.lanes} data-flow-lane={lane.kind}>
        <rect
          x={@mini.x_pill_l}
          y={lane.pill_y}
          width={@mini.pill_w}
          height={@mini.pill_h}
          rx={div(@mini.pill_h, 2)}
          fill={lane.fill}
          stroke={lane.pill_stroke}
          stroke-opacity={lane.pill_stroke_op}
          stroke-width="1"
        />
        <.mini_lane_glyph kind={lane.kind} gx={@mini.x_pill_l + 12} gy={lane.y} />
        <text
          x={@mini.x_pill_l + 21}
          y={lane.y + 3.7}
          font-size="11.5"
          font-weight="640"
          fill={lane.text_color}
          class="font-sans"
        >
          {lane.count}
        </text>
      </g>

      <%!-- Review & Merge gate nodes + micro labels --%>
      <g data-flow-gate="review" data-gate-state={@mini.gates.review_state}>
        <.gate_glyph_svg
          kind={:review}
          state={@mini.gates.review_state}
          cx={@mini.x_rev}
          cy={@mini.main_y}
        />
        <text
          x={@mini.x_rev}
          y={@mini.gate_label_y}
          font-size="10.5"
          font-weight="540"
          fill="var(--o-graphite)"
          text-anchor="middle"
          class="font-sans"
        >
          Review
        </text>
      </g>
      <g data-flow-gate="merge" data-gate-state={@mini.gates.merge_state}>
        <.gate_glyph_svg
          kind={:merge}
          state={@mini.gates.merge_state}
          cx={@mini.x_mrg}
          cy={@mini.main_y}
        />
        <text
          x={@mini.x_mrg}
          y={@mini.gate_label_y}
          font-size="10.5"
          font-weight="540"
          fill="var(--o-graphite)"
          text-anchor="middle"
          class="font-sans"
        >
          {@mini.merge_label}
        </text>
      </g>
    </svg>
    """
  end

  attr :kind, :atom, required: true, values: [:fail, :run, :pass, :empty]
  attr :gx, :integer, required: true
  attr :gy, :integer, required: true

  defp mini_lane_glyph(%{kind: :fail} = assigns) do
    ~H"""
    <path
      d={"M #{@gx - 2.8},#{@gy - 2.8} L #{@gx + 2.8},#{@gy + 2.8} M #{@gx + 2.8},#{@gy - 2.8} L #{@gx - 2.8},#{@gy + 2.8}"}
      fill="none"
      stroke="var(--o-stuck-ink)"
      stroke-width="1.6"
      stroke-linecap="round"
    />
    """
  end

  defp mini_lane_glyph(%{kind: :run} = assigns) do
    ~H"""
    <circle cx={@gx} cy={@gy} r="3.3" fill="none" stroke="var(--o-graphite)" stroke-width="1.5" />
    """
  end

  defp mini_lane_glyph(%{kind: :pass} = assigns) do
    ~H"""
    <path
      d={"M #{@gx - 3.3},#{@gy + 0.3} L #{@gx - 1.0},#{@gy + 2.7} L #{@gx + 3.5},#{@gy - 2.5}"}
      fill="none"
      stroke="var(--o-live-ink)"
      stroke-width="1.6"
      stroke-linecap="round"
      stroke-linejoin="round"
    />
    """
  end

  defp mini_lane_glyph(assigns) do
    ~H"""
    <circle cx={@gx} cy={@gy} r="2.1" fill="var(--o-graphite)" />
    """
  end

  attr :kind, :atom, required: true, values: [:review, :merge]
  attr :state, :atom, required: true
  attr :cx, :integer, required: true
  attr :cy, :integer, required: true

  defp gate_glyph_svg(%{kind: :review, state: :approved} = assigns) do
    ~H"""
    <circle
      cx={@cx}
      cy={@cy}
      r="8.2"
      fill="var(--o-live-wash)"
      stroke="var(--o-live-ink)"
      stroke-width="1.5"
    />
    <path
      d={"M #{@cx - 3.2},#{@cy + 0.3} L #{@cx - 0.9},#{@cy + 2.6} L #{@cx + 3.4},#{@cy - 2.4}"}
      fill="none"
      stroke="var(--o-live-ink)"
      stroke-width="1.6"
      stroke-linecap="round"
      stroke-linejoin="round"
    />
    """
  end

  defp gate_glyph_svg(%{kind: :review, state: :changes} = assigns) do
    ~H"""
    <polygon
      points={"#{@cx},#{@cy - 8.6} #{@cx + 8.6},#{@cy} #{@cx},#{@cy + 8.6} #{@cx - 8.6},#{@cy}"}
      fill="var(--o-turn-wash)"
      stroke="var(--o-turn-ink)"
      stroke-width="1.55"
      stroke-linejoin="round"
    />
    <circle cx={@cx} cy={@cy} r="2.1" fill="var(--o-turn-ink)" />
    """
  end

  defp gate_glyph_svg(%{kind: :review, state: :needed} = assigns) do
    ~H"""
    <polygon
      points={"#{@cx},#{@cy - 8.4} #{@cx + 8.4},#{@cy} #{@cx},#{@cy + 8.4} #{@cx - 8.4},#{@cy}"}
      fill="var(--o-raised)"
      stroke="var(--o-graphite)"
      stroke-width="1.55"
      stroke-linejoin="round"
    />
    """
  end

  defp gate_glyph_svg(%{kind: :review} = assigns) do
    ~H"""
    <circle
      cx={@cx}
      cy={@cy}
      r="7.5"
      fill="var(--o-raised)"
      stroke="var(--o-edge)"
      stroke-width="1.45"
    />
    <circle cx={@cx} cy={@cy} r="1.5" fill="var(--o-graphite)" />
    """
  end

  defp gate_glyph_svg(%{kind: :merge, state: :merged} = assigns) do
    ~H"""
    <circle cx={@cx} cy={@cy} r="8.2" fill="var(--o-ink)" stroke="var(--o-ink)" stroke-width="1.4" />
    <path
      d={"M #{@cx - 3.2},#{@cy + 0.3} L #{@cx - 0.9},#{@cy + 2.6} L #{@cx + 3.4},#{@cy - 2.4}"}
      fill="none"
      stroke="var(--o-canvas)"
      stroke-width="1.65"
      stroke-linecap="round"
      stroke-linejoin="round"
    />
    """
  end

  defp gate_glyph_svg(%{kind: :merge, state: :clean} = assigns) do
    ~H"""
    <circle
      cx={@cx}
      cy={@cy}
      r="8.2"
      fill="var(--o-live-wash)"
      stroke="var(--o-live-ink)"
      stroke-width="1.5"
    />
    <path
      d={"M #{@cx - 3.2},#{@cy + 0.3} L #{@cx - 0.9},#{@cy + 2.6} L #{@cx + 3.4},#{@cy - 2.4}"}
      fill="none"
      stroke="var(--o-live-ink)"
      stroke-width="1.6"
      stroke-linecap="round"
      stroke-linejoin="round"
    />
    """
  end

  defp gate_glyph_svg(%{kind: :merge, state: :conflict} = assigns) do
    ~H"""
    <circle
      cx={@cx}
      cy={@cy}
      r="8.2"
      fill="var(--o-stuck-wash)"
      stroke="var(--o-stuck-ink)"
      stroke-width="1.55"
    />
    <path
      d={"M #{@cx - 2.8},#{@cy - 2.8} L #{@cx + 2.8},#{@cy + 2.8} M #{@cx + 2.8},#{@cy - 2.8} L #{@cx - 2.8},#{@cy + 2.8}"}
      fill="none"
      stroke="var(--o-stuck-ink)"
      stroke-width="1.6"
      stroke-linecap="round"
    />
    """
  end

  defp gate_glyph_svg(%{kind: :merge, state: :closed} = assigns) do
    ~H"""
    <circle
      cx={@cx}
      cy={@cy}
      r="7.6"
      fill="var(--o-raised)"
      stroke="var(--o-edge)"
      stroke-width="1.45"
    />
    <path
      d={"M #{@cx - 2.7},#{@cy} L #{@cx + 2.7},#{@cy}"}
      fill="none"
      stroke="var(--o-graphite)"
      stroke-width="1.5"
      stroke-linecap="round"
    />
    """
  end

  defp gate_glyph_svg(%{kind: :merge} = assigns) do
    ~H"""
    <circle
      cx={@cx}
      cy={@cy}
      r="7.6"
      fill="var(--o-raised)"
      stroke="var(--o-edge)"
      stroke-width="1.5"
    />
    """
  end

  ## Expanded Vertical PR Pipeline Flowchart (Check Details Drawer & Thread Inspector)

  @doc """
  Expanded vertical branching DAG for the Check Details drawer and Thread
  Inspector: branch origin fanning out in parallel to named failing and running
  checks + toggleable passed summary, zero-drift 3-piece converge bridge,
  visibly off-track non-blocking advisory branch, Review and Merge gate stops,
  and a delicate dashed drop to clickable watcher chips.
  """
  attr :id, :string, required: true
  attr :group, :map, required: true
  attr :id_prefix, :string, default: "pr-detail"
  attr :class, :any, default: nil

  def pr_pipeline(assigns) do
    pipe =
      assigns.group
      |> PrWatchView.expanded_pipeline()
      |> normalize_terminal_merge_gate(assigns.group)

    pipe_passed_id = "#{assigns.id_prefix}-pipe-passed-#{assigns.group.id}"

    passed_toggle =
      JS.toggle(to: "##{assigns.id_prefix}-passed-list-#{assigns.group.id}", display: "grid")
      |> JS.toggle_attribute({"aria-expanded", "true", "false"},
        to: "##{assigns.id_prefix}-passed-btn-#{assigns.group.id}"
      )
      |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: "##{pipe_passed_id}")
      |> JS.toggle(to: "##{pipe_passed_id} [data-pipe-word]", display: "inline")

    advisory_toggle =
      JS.toggle(to: "##{assigns.id_prefix}-advisory-list-#{assigns.group.id}", display: "grid")
      |> JS.toggle_attribute({"aria-expanded", "true", "false"},
        to: "##{assigns.id_prefix}-advisory-btn-#{assigns.group.id}"
      )

    assigns =
      assign(assigns,
        pipe: pipe,
        pipe_passed_id: pipe_passed_id,
        passed_toggle: passed_toggle,
        advisory_toggle: advisory_toggle
      )

    ~H"""
    <div
      id={@id}
      data-pr-pipeline
      aria-label="Pull request pipeline diagram"
      class={[
        "flex min-w-0 max-w-full flex-col overflow-hidden rounded-xl border border-line bg-shelf px-3 py-3",
        @class
      ]}
    >
      <%!-- Branch origin --%>
      <div class="flex h-6 min-w-0 items-center gap-1">
        <svg
          class="block h-6 w-7 shrink-0"
          width="28"
          height="24"
          viewBox="0 0 28 24"
          aria-hidden="true"
        >
          <line
            x1="12"
            y1="15"
            x2="12"
            y2="24"
            stroke={@pipe.origin_stroke}
            stroke-width="1.5"
            stroke-dasharray={@pipe.origin_dash}
          />
          <circle
            :if={@pipe.draft?}
            cx="12"
            cy="11"
            r="4.2"
            fill="var(--o-raised)"
            stroke="var(--o-graphite)"
            stroke-width="1.5"
          />
          <circle :if={!@pipe.draft?} cx="12" cy="11" r="4.2" fill="var(--o-ink)" />
        </svg>
        <span class="min-w-0 flex-1 truncate font-mono text-caption font-semibold text-ink">
          {@pipe.branch}
        </span>
        <span class="shrink-0 font-mono text-caption text-graphite tabular-nums">
          {"#" <> Integer.to_string(@pipe.pr_number)}
        </span>
      </div>

      <%!-- Parallel check lanes with left fan-out & right fan-in SVG rails --%>
      <div class="flex w-full min-w-0 items-stretch">
        <svg
          class="block w-7 shrink-0"
          width="28"
          height={@pipe.total_h}
          viewBox={"0 0 28 #{@pipe.total_h}"}
          aria-hidden="true"
        >
          <path
            :for={r <- @pipe.rail_paths}
            d={r.left_d}
            fill="none"
            stroke={r.stroke}
            stroke-width="1.5"
            stroke-linecap="round"
            stroke-dasharray={r.dash}
          />
        </svg>

        <div class="flex min-w-0 flex-1 flex-col gap-1.5 pt-2 pb-2.5">
          <.pipeline_branch_node
            :for={node <- @pipe.nodes}
            node={node}
            passed_toggle={@passed_toggle}
            pipe_passed_id={@pipe_passed_id}
          />
        </div>

        <svg
          class="block w-5.5 shrink-0"
          width="22"
          height={@pipe.total_h}
          viewBox={"0 0 22 #{@pipe.total_h}"}
          aria-hidden="true"
        >
          <path
            :for={r <- @pipe.rail_paths}
            d={r.right_d}
            fill="none"
            stroke={r.stroke}
            stroke-width="1.5"
            stroke-linecap="round"
            stroke-dasharray={r.dash}
          />
        </svg>
      </div>

      <%!-- Zero-drift 3-piece converge bridge from right collector back to left spine x=12 --%>
      <div class="flex h-4.5 w-full items-stretch" aria-hidden="true">
        <svg class="block h-4.5 w-7 shrink-0" width="28" height="18" viewBox="0 0 28 18">
          <path
            d="M 28,9 Q 12,9 12,18"
            fill="none"
            stroke={@pipe.bridge_stroke}
            stroke-width="1.5"
            stroke-linecap="round"
            stroke-dasharray={@pipe.bridge_dash}
          />
        </svg>
        <div class="flex min-w-0 flex-1 items-center">
          <span class={[
            "w-full",
            if(@pipe.bridge_dashed?, do: "border-t-[1.5px] border-dashed", else: "h-[1.5px]"),
            bridge_mid_color(@pipe.gates.checks_state, @pipe.bridge_dashed?)
          ]} />
        </div>
        <svg class="block h-4.5 w-5.5 shrink-0" width="22" height="18" viewBox="0 0 22 18">
          <path
            d="M 14,0 Q 14,9 0,9"
            fill="none"
            stroke={@pipe.bridge_stroke}
            stroke-width="1.5"
            stroke-linecap="round"
            stroke-dasharray={@pipe.bridge_dash}
          />
        </svg>
      </div>

      <%!-- Detached non-blocking advisory branch (main spine flows straight past it!) --%>
      <div :if={@pipe.advisory} data-pipeline-advisory class="relative flex w-full pl-7">
        <svg
          class="pointer-events-none absolute top-0 left-0 block h-full w-7"
          width="28"
          aria-hidden="true"
        >
          <line
            x1="12"
            y1="0"
            x2="12"
            y2="100%"
            stroke={@pipe.bridge_stroke}
            stroke-width="1.5"
            stroke-dasharray={@pipe.bridge_dash}
          />
          <path
            d="M 12,4 Q 12,18 28,18"
            fill="none"
            stroke="var(--o-edge)"
            stroke-width="1.25"
            stroke-dasharray="2.5 2.5"
            stroke-linecap="round"
          />
        </svg>
        <div class="mt-0.5 mb-2.5 min-w-0 flex-1 rounded-sm border border-line bg-canvas transition-colors duration-(--o-dur-fast) hover:border-line-strong">
          <%= if @pipe.advisory.toggle? do %>
            <button
              type="button"
              phx-click={@advisory_toggle}
              class="grid w-full min-w-0 cursor-pointer gap-0.5 rounded-sm px-2.5 py-1.5 text-start transition-colors duration-(--o-dur-fast) hover:bg-hover focus-visible:outline-2 focus-visible:outline-focus"
            >
              <span class="flex min-w-0 items-center justify-between gap-1.5 text-caption text-ink-2">
                <span class={["min-w-0 truncate", @pipe.advisory.mono? && "font-mono"]}>
                  {@pipe.advisory.headline}
                </span>
                <span class="shrink-0 text-graphite">advisory</span>
              </span>
              <span class="text-caption text-graphite">{@pipe.advisory.detail}</span>
            </button>
          <% else %>
            <div class="grid min-w-0 gap-0.5 px-2.5 py-1.5">
              <span class="flex min-w-0 items-center justify-between gap-1.5 text-caption text-ink-2">
                <span class={["min-w-0 truncate", @pipe.advisory.mono? && "font-mono"]}>
                  {@pipe.advisory.headline}
                </span>
                <span class="shrink-0 text-graphite">advisory</span>
              </span>
              <span class="text-caption text-graphite">{@pipe.advisory.detail}</span>
            </div>
          <% end %>
        </div>
      </div>

      <%!-- Review gate row --%>
      <div
        data-pipeline-gate="review"
        data-gate-state={@pipe.gates.review_state}
        class="relative flex min-h-9 w-full pl-7"
      >
        <svg
          class="pointer-events-none absolute top-0 left-0 block h-full w-7"
          width="28"
          aria-hidden="true"
        >
          <line
            x1="12"
            y1="0"
            x2="12"
            y2="6"
            stroke={@pipe.bridge_stroke}
            stroke-width="1.5"
            stroke-dasharray={@pipe.bridge_dash}
          />
          <line
            x1="12"
            y1="22"
            x2="12"
            y2="100%"
            stroke={@pipe.rev_down_stroke}
            stroke-width="1.5"
            stroke-dasharray={@pipe.rev_down_dash}
          />
          <.gate_glyph_svg kind={:review} state={@pipe.gates.review_state} cx={12} cy={14} />
        </svg>
        <div class="flex min-w-0 flex-1 flex-col gap-0.5 pt-1.5 pb-2.5 pl-0.5">
          <div class="flex flex-wrap items-baseline justify-between gap-2">
            <span class="text-caption font-semibold text-ink">Review</span>
            <span class={["text-caption font-semibold", review_tone_class(@pipe.gates.review_state)]}>
              {@pipe.review_label}
            </span>
          </div>
          <span :if={@pipe.review_sub} class="text-caption text-graphite tabular-nums">
            {@pipe.review_sub}
          </span>
        </div>
      </div>

      <%!-- Merge gate row --%>
      <div
        data-pipeline-gate="merge"
        data-gate-state={@pipe.gates.merge_state}
        class="relative flex min-h-9 w-full pl-7"
      >
        <svg
          class="pointer-events-none absolute top-0 left-0 block h-full w-7"
          width="28"
          aria-hidden="true"
        >
          <line
            x1="12"
            y1="0"
            x2="12"
            y2="6"
            stroke={@pipe.rev_down_stroke}
            stroke-width="1.5"
            stroke-dasharray={@pipe.rev_down_dash}
          />
          <line
            :if={@pipe.watchers != []}
            x1="12"
            y1="22"
            x2="12"
            y2="100%"
            stroke="var(--o-edge)"
            stroke-width="1.35"
            stroke-dasharray="3 2.5"
          />
          <.gate_glyph_svg kind={:merge} state={@pipe.gates.merge_state} cx={12} cy={14} />
        </svg>
        <div class={[
          "flex min-w-0 flex-1 flex-col gap-0.5 pt-1.5 pl-0.5",
          if(@pipe.watchers != [], do: "pb-1", else: "pb-0.5")
        ]}>
          <div class="flex flex-wrap items-baseline justify-between gap-2">
            <span class="text-caption font-semibold text-ink">Merge</span>
            <span class={["text-caption font-semibold", merge_tone_class(@pipe.gates.merge_state)]}>
              {@pipe.merge_label}
            </span>
          </div>
          <span :if={@pipe.merge_sub} class="text-caption text-graphite">
            {@pipe.merge_sub}
          </span>
        </div>
      </div>

      <%!-- Delicate dashed watch drop down to clickable watcher chips --%>
      <div :if={@pipe.watchers != []} data-pipeline-watchers class="grid min-w-0 grid-cols-1 gap-1">
        <div class="flex h-5 w-full items-center">
          <svg
            class="block h-5 w-7 shrink-0"
            width="28"
            height="20"
            viewBox="0 0 28 20"
            aria-hidden="true"
          >
            <line
              x1="12"
              y1="0"
              x2="12"
              y2="15"
              stroke="var(--o-edge)"
              stroke-width="1.35"
              stroke-dasharray="3 2.5"
              stroke-linecap="round"
            />
            <path
              d="M 8.5,11.5 L 12,15.8 L 15.5,11.5"
              fill="none"
              stroke="var(--o-edge)"
              stroke-width="1.35"
              stroke-linecap="round"
              stroke-linejoin="round"
            />
          </svg>
          <span class="pl-0.5 text-caption text-graphite">
            {if @pipe.ended?, do: "Watched by", else: "Watching"}
          </span>
        </div>
        <div class="flex min-w-0 flex-wrap items-center gap-1.5 pl-0.5">
          <a
            :for={w <- @pipe.watchers}
            href={"##{@id_prefix}-watcher-#{w.watch_id}"}
            class="inline-flex min-w-0 max-w-full items-center gap-1.5 overflow-hidden rounded-full border border-line bg-raised py-0.5 pr-2 pl-1 text-caption font-medium text-ink transition-colors duration-(--o-dur-fast) hover:border-edge hover:bg-hover"
          >
            <span :if={w.mark} class="shrink-0"><.agent_mark mark={w.mark} size={14} /></span>
            <span class="min-w-0 truncate">{w.name}</span>
          </a>
        </div>
      </div>
    </div>
    """
  end

  attr :node, :map, required: true
  attr :passed_toggle, :any, required: true
  attr :pipe_passed_id, :string, default: nil

  defp pipeline_branch_node(%{node: %{toggle_passed?: true}} = assigns) do
    ~H"""
    <div
      data-pipeline-node={@node.kind}
      class={[
        "rounded-sm border transition-colors duration-(--o-dur-fast)",
        pipeline_node_box(:pass, true)
      ]}
    >
      <button
        id={@pipe_passed_id}
        type="button"
        aria-expanded="false"
        phx-click={@passed_toggle}
        class="flex h-7.5 w-full min-w-0 cursor-pointer items-center justify-between gap-1.5 rounded-sm px-2.5 text-caption text-live-ink transition-colors duration-(--o-dur-fast) hover:bg-hover focus-visible:outline-2 focus-visible:outline-focus"
      >
        <span class="inline-flex min-w-0 flex-1 items-center gap-1.5">
          <.pipeline_node_glyph kind={@node.kind} />
          <span class="truncate font-medium">{@node.name}</span>
        </span>
        <span :if={@node.tag == "Show"} class="shrink-0 font-semibold">
          <span data-pipe-word>Show</span><span data-pipe-word class="hidden">Hide</span>
        </span>
        <span :if={@node.tag && @node.tag != "Show"} class="shrink-0 font-semibold">{@node.tag}</span>
      </button>
    </div>
    """
  end

  defp pipeline_branch_node(%{node: %{url: url}} = assigns) when is_binary(url) do
    ~H"""
    <a
      data-pipeline-node={@node.kind}
      href={@node.url}
      target="_blank"
      rel="noopener noreferrer"
      class={[
        "flex h-7.5 w-full min-w-0 items-center justify-between gap-1.5 rounded-sm border px-2.5 text-caption transition-colors duration-(--o-dur-fast)",
        pipeline_node_box(@node.kind, true)
      ]}
    >
      <span class="inline-flex min-w-0 flex-1 items-center gap-1.5">
        <.pipeline_node_glyph kind={@node.kind} />
        <span class={["truncate font-medium", @node.mono? && "font-mono"]}>{@node.name}</span>
      </span>
      <span class="inline-flex shrink-0 items-center gap-1 font-semibold">
        <span :if={@node.tag}>{@node.tag}</span>
        <.icon name="hero-arrow-top-right-on-square-micro" class="size-3" />
      </span>
    </a>
    """
  end

  defp pipeline_branch_node(assigns) do
    ~H"""
    <div
      data-pipeline-node={@node.kind}
      data-static-chip
      class={[
        "flex h-7.5 w-full min-w-0 cursor-default select-none items-center justify-between gap-1.5 rounded-sm border px-2.5 text-caption",
        pipeline_node_box(@node.kind, false)
      ]}
    >
      <span class="inline-flex min-w-0 flex-1 items-center gap-1.5">
        <.pipeline_node_glyph kind={@node.kind} />
        <span class={["truncate font-medium", @node.mono? && "font-mono"]}>{@node.name}</span>
      </span>
      <span :if={@node.tag} class="shrink-0 font-semibold">{@node.tag}</span>
    </div>
    """
  end

  attr :kind, :atom, required: true

  defp pipeline_node_glyph(%{kind: :fail} = assigns) do
    ~H"""
    <.icon name="hero-x-mark-micro" class="size-3.5 shrink-0 text-stuck-ink" />
    """
  end

  defp pipeline_node_glyph(%{kind: :pass} = assigns) do
    ~H"""
    <.icon name="hero-check-micro" class="size-3.5 shrink-0 text-live-ink" />
    """
  end

  defp pipeline_node_glyph(%{kind: :run} = assigns) do
    ~H"""
    <span class="inline-flex size-3.5 shrink-0 items-center justify-center" aria-hidden="true">
      <span class="size-2 rounded-full border-[1.5px] border-graphite" />
    </span>
    """
  end

  defp pipeline_node_glyph(assigns) do
    ~H"""
    <span class="inline-flex size-3.5 shrink-0 items-center justify-center" aria-hidden="true">
      <span class="size-2 rounded-full border border-line-strong" />
    </span>
    """
  end

  defp normalize_terminal_mini_flow(mini, group) do
    status =
      case group do
        %{snapshot: %{status: s}} -> s
        _ -> nil
      end

    merge_state =
      case mini do
        %{gates: %{merge_state: ms}} -> ms
        _ -> nil
      end

    terminal_word =
      cond do
        status == :merged or merge_state == :merged -> "Merged"
        status == :closed or merge_state == :closed -> "Closed"
        true -> nil
      end

    if terminal_word do
      aria =
        case mini[:aria_label] do
          label when is_binary(label) ->
            String.replace(label, "Checking mergeability", terminal_word)

          other ->
            other
        end

      %{mini | merge_label: terminal_word, aria_label: aria}
    else
      mini
    end
  end

  defp normalize_terminal_merge_gate(pipe, group) do
    status =
      case group do
        %{snapshot: %{status: s}} -> s
        _ -> nil
      end

    merge_state =
      case pipe do
        %{gates: %{merge_state: ms}} -> ms
        _ -> nil
      end

    cond do
      status == :merged or merge_state == :merged ->
        %{pipe | merge_label: "Merged", merge_sub: nil}

      status == :closed or merge_state == :closed ->
        %{pipe | merge_label: "Closed", merge_sub: nil}

      true ->
        pipe
    end
  end

  defp pipeline_node_box(:fail, true),
    do: "bg-stuck-wash border-stuck-ink/35 text-stuck-ink hover:border-stuck-ink"

  defp pipeline_node_box(:fail, false),
    do: "bg-stuck-wash border-stuck-ink/35 text-stuck-ink"

  defp pipeline_node_box(:run, true),
    do: "bg-raised border-line-strong text-ink-2 hover:border-edge"

  defp pipeline_node_box(:run, false),
    do: "bg-raised border-line text-ink-2"

  defp pipeline_node_box(:pass, true),
    do: "bg-live-wash border-live-ink/35 text-live-ink hover:border-live-ink"

  defp pipeline_node_box(:pass, false),
    do: "bg-live-wash border-live-ink/25 text-live-ink"

  defp pipeline_node_box(_, _interactive?),
    do: "bg-raised border-line text-graphite"

  defp bridge_mid_color(:fail, false), do: "bg-stuck-ink"
  defp bridge_mid_color(:pass, false), do: "bg-live-ink"
  defp bridge_mid_color(:run, true), do: "border-graphite"
  defp bridge_mid_color(_, true), do: "border-line-strong"
  defp bridge_mid_color(_, false), do: "bg-line-strong"

  defp review_tone_class(:approved), do: "text-live-ink"
  defp review_tone_class(:changes), do: "text-turn-ink"
  defp review_tone_class(_), do: "text-graphite"

  defp merge_tone_class(:clean), do: "text-live-ink"
  defp merge_tone_class(:conflict), do: "text-stuck-ink"
  defp merge_tone_class(:merged), do: "text-ink"
  defp merge_tone_class(_), do: "text-graphite"

  defp watcher_axis_pad(1, :panel), do: "panel:pt-1"
  defp watcher_axis_pad(2, :panel), do: "panel:pt-3.5"
  defp watcher_axis_pad(_, :panel), do: "panel:pt-6"
  defp watcher_axis_pad(1, :desk), do: "desk:pt-1"
  defp watcher_axis_pad(2, :desk), do: "desk:pt-3.5"
  defp watcher_axis_pad(_, :desk), do: "desk:pt-6"

  attr :state, :atom, required: true, values: [:failed, :running, :passed]

  defp check_glyph(%{state: :failed} = assigns) do
    ~H"""
    <.icon
      name="hero-x-mark-micro"
      class="size-3.5 shrink-0 text-stuck-ink transition-colors duration-(--o-dur-fast) motion-reduce:transition-none"
    />
    """
  end

  defp check_glyph(%{state: :passed} = assigns) do
    ~H"""
    <.icon
      name="hero-check-micro"
      class="size-3.5 shrink-0 text-live-ink transition-colors duration-(--o-dur-fast) motion-reduce:transition-none"
    />
    """
  end

  defp check_glyph(%{state: :running} = assigns) do
    ~H"""
    <span class="inline-flex size-3.5 shrink-0 items-center justify-center transition-colors duration-(--o-dur-fast) motion-reduce:transition-none">
      <span class="size-2.5 rounded-full border border-graphite" />
    </span>
    """
  end

  ## Shared PR Row (Board, Compact Inspector, Project Work)

  @doc """
  Shared pull request row inside a single aligned `divide-y divide-line` list
  (raised bands on `/prs` and `#project-prs`, recessed `canvas` for folded
  ended PRs, and compact rows inside Thread Inspector):
    * `variant={:board}` — aligned desktop columns (`flex-1` title/repo/lamp,
      `w-76` branching mini-flowchart with dashed watch edge, `w-40` watcher,
      row menu button) stacking cleanly on 390 px phone.
    * `variant={:compact}` — Thread Inspector Ledger row without an enclosed
      card; clicking the mini-flowchart swaps the Inspector body in place.
    * `variant={:project}` — Project Work `#project-prs` row with branching
      mini-flowchart and primary watcher chip.
  """
  attr :id, :string, default: nil
  attr :group, :map, required: true
  attr :variant, :atom, default: :board, values: [:board, :compact, :project]
  attr :surface, :atom, default: :raised, values: [:raised, :canvas]
  attr :show_domain, :boolean, default: true
  attr :on_open, :string, default: "open_details"
  attr :on_check_now, :string, default: "check_now_watch"
  attr :target, :any, default: nil
  attr :id_prefix, :string, default: "pr-row"
  attr :page, :string, default: "/prs"
  attr :selected, :boolean, default: false

  def pr_row(%{variant: :board} = assigns) do
    primary = assigns.group.primary_watcher
    hard_failures = Enum.reject(assigns.group.failing_watchers, & &1.deferred?)
    lane_count = assigns.group |> PrWatchView.mini_flow() |> Map.fetch!(:lane_count)

    assigns =
      assign(assigns,
        primary: primary,
        ask: PrWatchView.ask_subject(assigns.group),
        row: assigns.id || "#{assigns.id_prefix}-#{assigns.group.id}",
        hard_failures: hard_failures,
        watcher_pad: watcher_axis_pad(lane_count, :panel)
      )

    ~H"""
    <li
      id={@row}
      data-pr-row
      data-pr-key={"#{@group.repo_slug}##{@group.pr_number}"}
      aria-current={@selected && "true"}
      class={[
        current_bar(:row),
        "relative min-w-0 transition-colors duration-(--o-dur-fast)",
        if(@surface == :raised, do: "px-4 py-3.5", else: "px-1 py-3.5")
      ]}
    >
      <span
        :if={@group.band == :attention and not @selected}
        aria-hidden="true"
        data-attention-accent
        class={[
          "pointer-events-none absolute inset-y-3 left-0 w-0.5 rounded-r-full",
          if(@group.lamp.kind == "stuck", do: "bg-stuck", else: "bg-turn-ink")
        ]}
      />
      <div class="grid min-w-0 gap-3 panel:flex panel:items-start panel:gap-3">
        <%!-- Title, repo ref, and one leading status lamp --%>
        <div class="grid min-w-0 flex-1 gap-1">
          <div class="flex min-w-0 items-start justify-between gap-2">
            <.title_link group={@group} class="flex-1 text-body" />
            <div class="-mt-1 -mr-1.5 flex shrink-0 items-center panel:hidden">
              <.ask_button id={"pr-ask-phone-" <> @group.id} subject={@ask} beside={@row} />
              <.row_menu_button id={"pr-menu-phone-" <> @group.id} />
            </div>
          </div>

          <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-0.5 text-caption text-graphite">
            <span class="truncate font-mono">{@group.ref}</span>
            <.instance_tag :for={name <- tagged(@group)} name={name} />
            <.lamp :if={@group[:down]} kind="quiet" variant={:text}>Offline</.lamp>
            <.domain_tag :if={@show_domain && @group.domain} domain={@group.domain} />
          </div>

          <div class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 pt-0.5">
            <.lamp kind={@group.lamp.kind} variant={:text} data-ink-fact>{@group.lamp.words}</.lamp>
            <.state_age id={@row <> "-age"} since={@group.since} />
          </div>
        </div>

        <%!-- Branching hairline mini-flowchart column (with desktop watch edge) --%>
        <div class="min-w-0 panel:w-76 panel:shrink-0">
          <.check_strip
            id={"pr-strip-" <> @group.id}
            group={@group}
            on_open={@on_open}
            target={@target}
            variant={:row}
          />
        </div>

        <%!-- Primary watcher + extra watcher count --%>
        <div class={[
          "flex min-w-0 items-center justify-between gap-2 panel:w-40 panel:shrink-0",
          @watcher_pad
        ]}>
          <.watcher_link watcher={@primary} />
          <.button
            :if={@group.extra_watchers_count > 0}
            id={"pr-watchers-more-" <> @group.id}
            type="button"
            intent={:tertiary}
            size="xs"
            aria-label={"#{@group.extra_watchers_count} more watching #{@group.ref}"}
            phx-click={@on_open}
            phx-value-id={@group.id}
            phx-target={@target}
            class="shrink-0 tabular-nums"
          >
            +{@group.extra_watchers_count}
          </.button>
        </div>

        <%!-- Desktop row menu button --%>
        <div class="hidden shrink-0 panel:flex panel:items-center panel:pt-0.5">
          <.ask_button id={"pr-ask-" <> @group.id} subject={@ask} beside={@row} />
          <.row_menu_button id={"pr-menu-" <> @group.id} />
        </div>
      </div>

      <%!-- Inline failure notice with Diagnose when any watcher failed or lost access --%>
      <div :if={@hard_failures != []} class="mt-2.5 grid gap-2">
        <.failure
          :for={fw <- @hard_failures}
          id={"pr-row-failure-" <> fw.watch_id}
          failure={PrWatchView.pr_failure(fw.watch, @page)}
          there={fw[:instance]}
        >
          <:title :if={length(@group.watchers) > 1}>{fw.name}</:title>
          {fw.error_words}
          <:retry :if={fw.watch.status == :active}>
            <.button
              id={"pr-row-retry-" <> fw.watch_id}
              type="button"
              size="xs"
              intent={:secondary}
              phx-click={@on_check_now}
              phx-value-id={fw.watch_id}
              phx-target={@target}
            >
              Check now
            </.button>
          </:retry>
        </.failure>
      </div>
    </li>
    """
  end

  def pr_row(%{variant: :compact} = assigns) do
    hard_failures = Enum.reject(assigns.group.failing_watchers, & &1.deferred?)
    assigns = assign(assigns, hard_failures: hard_failures)

    ~H"""
    <li id={"#{@id_prefix}-#{@group.id}"} data-pr-row class="grid min-w-0 gap-1.5 py-3">
      <div class="grid min-w-0 gap-0.5">
        <.title_link group={@group} class="text-body-sm" />
        <span class="truncate font-mono text-caption text-graphite">{@group.ref}</span>
      </div>

      <.check_strip
        id={"#{@id_prefix}-strip-#{@group.id}"}
        group={@group}
        on_open={@on_open}
        target={@target}
        variant={:compact}
      />

      <div
        :if={@group.lamp.code not in [:running, :passing, :watching]}
        class="flex flex-wrap items-center gap-2"
      >
        <.lamp kind={@group.lamp.kind} variant={:text}>{@group.lamp.words}</.lamp>
        <.state_age id={"#{@id_prefix}-age-#{@group.id}"} since={@group.since} />
      </div>

      <.failure
        :for={fw <- @hard_failures}
        id={"#{@id_prefix}-failure-#{fw.watch_id}"}
        failure={PrWatchView.pr_failure(fw.watch, @page)}
      >
        {fw.error_words}
      </.failure>
    </li>
    """
  end

  def pr_row(%{variant: :project} = assigns) do
    primary = assigns.group.primary_watcher
    hard_failures = Enum.reject(assigns.group.failing_watchers, & &1.deferred?)
    lane_count = assigns.group |> PrWatchView.mini_flow() |> Map.fetch!(:lane_count)

    assigns =
      assign(assigns,
        primary: primary,
        hard_failures: hard_failures,
        watcher_pad: watcher_axis_pad(lane_count, :desk)
      )

    ~H"""
    <li id={"#{@id_prefix}-#{@group.id}"} data-pr-row class="relative min-w-0 px-4 py-3">
      <span
        :if={@group.band == :attention}
        aria-hidden="true"
        data-attention-accent
        class={[
          "pointer-events-none absolute inset-y-3 left-0 w-0.5 rounded-r-full",
          if(@group.lamp.kind == "stuck", do: "bg-stuck", else: "bg-turn-ink")
        ]}
      />
      <div class="grid min-w-0 gap-2 desk:flex desk:items-start desk:gap-3">
        <div class="grid min-w-0 flex-1 gap-0.5">
          <.title_link group={@group} class="text-body" />
          <div class="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-caption text-graphite">
            <span class="truncate font-mono">{@group.ref}</span>
            <.instance_tag :for={name <- tagged(@group)} name={name} />
            <.lamp :if={@group[:down]} kind="quiet" variant={:text}>Offline</.lamp>
            <.lamp
              :if={@group.lamp.code not in [:running, :passing, :watching]}
              kind={@group.lamp.kind}
              variant={:text}
            >
              {@group.lamp.words}
            </.lamp>
            <.state_age id={"#{@id_prefix}-age-#{@group.id}"} since={@group.since} />
          </div>
        </div>

        <div class="min-w-0 desk:w-76 desk:shrink-0">
          <.check_strip
            id={"#{@id_prefix}-strip-#{@group.id}"}
            group={@group}
            on_open={@on_open}
            target={@target}
            variant={:project}
          />
        </div>

        <div class={[
          "flex min-w-0 items-center justify-between gap-2 desk:w-36 desk:shrink-0",
          @watcher_pad
        ]}>
          <.watcher_link watcher={@primary} />
          <.button
            :if={@group.extra_watchers_count > 0}
            type="button"
            intent={:tertiary}
            size="xs"
            phx-click={@on_open}
            phx-value-id={@group.id}
            phx-target={@target}
            class="shrink-0 tabular-nums"
          >
            +{@group.extra_watchers_count}
          </.button>
        </div>
      </div>

      <.failure
        :for={fw <- @hard_failures}
        id={"#{@id_prefix}-failure-#{fw.watch_id}"}
        failure={PrWatchView.pr_failure(fw.watch, @page)}
        class="mt-2"
      >
        {fw.error_words}
      </.failure>
    </li>
    """
  end

  @doc """
  How long ago the pull request reached the state beside it, short (`OnticWeb.PrAge`), with the
  full words in its title and for screen readers. The browser counts on by itself, so nothing is
  read for it. Nothing stands here where the time is not known.
  """
  attr :id, :string, required: true
  attr :since, :map, required: true
  attr :class, :any, default: nil

  def state_age(%{since: nil} = assigns), do: ~H""

  def state_age(assigns) do
    now = DateTime.utc_now()

    assigns =
      assign(assigns,
        short: PrAge.short(assigns.since, now),
        full: PrAge.full(assigns.since, now),
        exact: PrAge.exact(assigns.since, now),
        date: PrAge.date(assigns.since.at, now)
      )

    ~H"""
    <time
      id={@id}
      phx-hook=".StateAge"
      datetime={DateTime.to_iso8601(@since.at)}
      title={@full}
      data-word={@since.word}
      data-lasts={@since.lasts?}
      data-exact={@exact}
      data-date={@date}
      class={["shrink-0 whitespace-nowrap text-caption text-graphite tabular-nums", @class]}
    >
      <span aria-hidden="true">{@short}</span>
      <span class="sr-only">{@full}</span>
    </time>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".StateAge">
      // The words of OnticWeb.PrAge, counted on while the page is open. One timer for all rows.
      const rows = new Set()
      let timer
      const count = (n, unit, lasts) => n + " " + unit + (n === 1 ? "" : "s") + (lasts === undefined ? " ago" : "")
      const said = (minutes, lasts) =>
        minutes < 1 ? ["now", lasts === undefined && "just now"]
          : minutes < 60 ? [minutes + "m", count(minutes, "minute", lasts)]
          : minutes < 1440 ? [Math.floor(minutes / 60) + "h", count(Math.floor(minutes / 60), "hour", lasts)]
          : minutes < 10080 ? [Math.floor(minutes / 1440) + "d", count(Math.floor(minutes / 1440), "day", lasts)]
          : null
      const draw = el => {
        const {word, exact, date, lasts} = el.dataset
        const words = said(Math.floor((Date.now() - Date.parse(el.dateTime)) / 60000), lasts)
        const long = words && words[1]
        const full = word + (lasts === undefined
          ? (long ? " " + long + ", " : " ") + exact
          : (long ? " for " + long + ", since " : " since ") + exact)
        const [short, all] = el.children
        if (short.textContent !== (words ? words[0] : date)) short.textContent = words ? words[0] : date
        if (el.title !== full) el.title = all.textContent = full
      }

      export default {
        mounted() {
          rows.add(this.el)
          timer ||= setInterval(() => rows.forEach(draw), 20000)
          draw(this.el)
        },
        updated() { draw(this.el) },
        destroyed() {
          rows.delete(this.el)
          if (rows.size) return
          clearInterval(timer)
          timer = null
        }
      }
    </script>
    """
  end

  ## Inline Thread Receipt (at pr.watch calls & beneath PR wake messages)

  @doc """
  Compact inline receipt rendered strictly in the human-facing thread stream
  at successful `pr.watch` calls and beneath PR wake messages. Updates in place
  from the thread's live PR watch state and opens the Inspector at that exact
  watch.
  """
  attr :id, :string, required: true
  attr :group, :map, required: true
  attr :on_open, :string, default: "open_pr_details"
  attr :show_header, :boolean, default: true
  attr :class, :any, default: nil

  def inline_receipt(assigns) do
    ~H"""
    <div
      id={@id}
      data-pr-receipt
      class={[
        "mt-1.5 grid min-w-0 gap-1 rounded-lg border border-line bg-raised px-3 py-2",
        @class
      ]}
    >
      <div
        :if={@show_header}
        class="flex min-w-0 items-center gap-1.5 text-meta font-medium text-ink"
      >
        <.icon name="hero-code-bracket-square-micro" class="size-3.5 shrink-0 text-icon" />
        <span class="truncate">Watching {@group.ref}</span>
      </div>
      <.check_strip
        id={@id <> "-strip"}
        group={@group}
        on_open={@on_open}
        variant={:inline}
        show_chevron
      />
    </div>
    """
  end

  ## Check Details Drawer & Shared Details Body

  @doc """
  Shared check-evidence drawer (`<.sheet desk={:drawer} detents={[:large]}>`)
  used on `/prs`, Project Work, and Workers.
  """
  attr :group, :map, required: true
  attr :now, DateTime, required: true
  attr :close, :string, default: "close_details"
  attr :on_check_now, :any, default: "check_now_watch"
  attr :on_edit_wake, :any, default: "edit_wake_on"
  attr :on_stop, :any, default: "stop_pr_watch"
  attr :on_add_watcher, :any, default: nil
  attr :account_exhausted, :any, default: false
  attr :page, :string, default: "/prs"

  attr :asked, :any,
    default: [],
    doc: "`{watch_id, action}` of what another machine was asked and did not answer yet"

  def pr_details_drawer(assigns) do
    ~H"""
    <.sheet
      id={"pr-details-" <> @group.id}
      close={@close}
      desk={:drawer}
      detents={[:large]}
      pad={false}
      key={@group.id}
      role="dialog"
      aria-labelledby={"pr-details-title-" <> @group.id}
    >
      <header class="flex shrink-0 items-center gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
        <h2
          id={"pr-details-title-" <> @group.id}
          class="min-w-0 flex-1 truncate text-body font-semibold text-ink"
        >
          Pull request
        </h2>
        <.icon_button
          id={"pr-details-close-" <> @group.id}
          icon="hero-x-mark"
          label="Close"
          phx-click={@close}
          data-overlay-close
          class="-my-2 -mr-2"
        />
      </header>
      <div
        id={"pr-details-body-" <> @group.id}
        class="grid min-h-0 min-w-0 flex-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 pt-4 pb-safe-sheet"
      >
        <.check_details_body
          group={@group}
          now={@now}
          on_check_now={@on_check_now}
          on_edit_wake={@on_edit_wake}
          on_stop={@on_stop}
          on_add_watcher={@on_add_watcher}
          account_exhausted={@account_exhausted}
          asked={@asked}
          page={@page}
        />
      </div>
    </.sheet>
    """
  end

  @doc """
  Shared check-evidence body rendered inside `pr_details_drawer/1` AND in place
  inside Thread Inspector (never stacking a second drawer over the Inspector).
  """
  attr :group, :map, required: true
  attr :now, DateTime, required: true
  attr :on_check_now, :any, default: "check_now_watch"
  attr :on_edit_wake, :any, default: "edit_wake_on"
  attr :on_stop, :any, default: "stop_pr_watch"
  attr :on_add_watcher, :any, default: nil
  attr :on_back, :any, default: nil
  attr :back_label, :string, default: "Back to Ledger"
  attr :account_exhausted, :any, default: false
  attr :page, :string, default: "/prs"
  attr :id_prefix, :string, default: "pr-detail"

  attr :asked, :any,
    default: [],
    doc: "`{watch_id, action}` of what another machine was asked and did not answer yet"

  def check_details_body(assigns) do
    checks = assigns.group.checks
    active = Enum.filter(assigns.group.watchers, &(&1.watch.status == :active))
    active_watch = Enum.find(active, List.first(active), &(&1[:down] != true))

    exhausted_at =
      case assigns.account_exhausted,
        do: (
          {true, at} -> at
          _ -> nil
        )

    assigns =
      assign(assigns,
        checks: checks,
        active_watch: active_watch,
        checking?: active_watch != nil and {active_watch.watch_id, :check_now} in assigns.asked,
        exhausted_at: exhausted_at
      )

    ~H"""
    <div id={"#{@id_prefix}-#{@group.id}"} class="grid min-w-0 grid-cols-1 gap-4">
      <div :if={@on_back} class="-mx-2">
        <.button
          id={"#{@id_prefix}-back"}
          type="button"
          intent={:tertiary}
          size="xs"
          phx-click={@on_back}
        >
          <.icon name="hero-chevron-left-micro" class="size-3.5" />
          {@back_label}
        </.button>
      </div>

      <%!-- PR identity --%>
      <div class="grid min-w-0 gap-1">
        <div class="flex flex-wrap items-center gap-2">
          <h3 class="text-body font-semibold text-ink wrap-anywhere">{@group.title}</h3>
          <.instance_tag :for={name <- tagged(@group)} name={name} />
          <.lamp :if={@group[:down]} kind="quiet" variant={:text}>Offline</.lamp>
        </div>
        <p class="truncate font-mono text-caption text-graphite">{@group.ref}</p>
        <p :if={@group.head_ref} data-head-ref class="truncate font-mono text-caption text-graphite">
          {@group.head_ref}
        </p>
      </div>

      <%!-- Top actions: Open PR + Check now --%>
      <div class="flex flex-wrap items-center gap-2">
        <.button
          id={"#{@id_prefix}-open-pr-#{@group.id}"}
          size="sm"
          intent={:secondary}
          href={@group.href}
          target="_blank"
          rel="noopener noreferrer"
        >
          Open PR
        </.button>
        <.button
          :if={@active_watch}
          id={"#{@id_prefix}-check-now-#{@group.id}"}
          type="button"
          size="sm"
          intent={:tertiary}
          disabled={@checking? or not is_nil(@exhausted_at) or @group[:down] == true}
          phx-click={@on_check_now}
          phx-value-id={@active_watch.watch_id}
          phx-disable-with="Checking"
        >
          <.spinner :if={@checking?} />
          <.icon :if={!@checking?} name="hero-arrow-path-mini" class="size-4" />
          {if @checking?, do: "Checking", else: "Check now"}
        </.button>
      </div>

      <p :if={@exhausted_at} class="text-caption text-graphite">
        GitHub API budget resets at {Stamp.stamp(@exhausted_at, @now)}. Manual checks resume then.
      </p>

      <%!-- Failures (never leaking PR title, branch, or check names to Diagnose) --%>
      <div :if={@group.failing_watchers != []} class="grid gap-2">
        <%= for fw <- @group.failing_watchers do %>
          <%= if fw.deferred? do %>
            <p
              id={"#{@id_prefix}-deferred-#{fw.watch_id}"}
              class="text-meta text-graphite"
            >
              {fw.error_words}
            </p>
          <% else %>
            <.failure
              id={"#{@id_prefix}-failure-#{fw.watch_id}"}
              failure={PrWatchView.pr_failure(fw.watch, @page)}
              there={fw[:instance]}
            >
              <:title :if={length(@group.watchers) > 1}>{fw.name}</:title>
              {fw.error_words}
            </.failure>
          <% end %>
        <% end %>
      </div>

      <.live_component
        module={OnticWeb.PullCost}
        id={"#{@id_prefix}-cost-#{@group.id}"}
        group={@group}
      />

      <%!-- Expanded vertical PR pipeline flowchart --%>
      <section
        id={"#{@id_prefix}-pipeline-sec-#{@group.id}"}
        class="grid min-w-0 grid-cols-1 gap-2.5 border-t border-line pt-4"
      >
        <h4 class="text-meta font-semibold text-graphite">Pipeline</h4>
        <.pr_pipeline
          id={"#{@id_prefix}-pipeline-#{@group.id}"}
          group={@group}
          id_prefix={@id_prefix}
        />

        <%!-- Completeness notes for local cap or upstream pagination --%>
        <div :if={@checks.capped? || @checks.truncated?} class="grid gap-1 text-caption text-graphite">
          <p :if={@checks.capped?}>
            Showing {@checks.shown} of {@checks.total} checks.
          </p>
          <p :if={@checks.truncated?}>
            GitHub returned part of the check list.
          </p>
          <.link
            href={@group.href <> "/checks"}
            target="_blank"
            rel="noopener noreferrer"
            class="font-medium text-ink-2 underline hover:text-ink"
          >
            View all checks on GitHub
          </.link>
        </div>
      </section>

      <%!-- Checks detail lists (Failed & Running open, Passed & Advisory behind disclosures) --%>
      <section
        :if={
          @checks.failed != [] or @checks.running != [] or @checks.passed != [] or
            @checks.advisory != []
        }
        id={"#{@id_prefix}-checks-#{@group.id}"}
        class="grid min-w-0 grid-cols-1 gap-3 border-t border-line pt-4"
      >
        <%!-- Failed checks: open by default --%>
        <div :if={@checks.failed != []} class="grid gap-2">
          <h5 class="flex items-center gap-1.5 text-caption font-semibold text-stuck-ink">
            Failed
            <.badge tone={:quiet}>{length(@checks.failed)}</.badge>
          </h5>
          <ul class="grid gap-1">
            <.check_run_row :for={c <- @checks.failed} check={c} />
          </ul>
        </div>

        <%!-- Running checks: open by default on live PRs --%>
        <div
          :if={@checks.running != [] and @group.snapshot.status not in [:merged, :closed]}
          class="grid gap-2"
        >
          <h5 class="flex items-center gap-1.5 text-caption font-semibold text-graphite">
            Running
            <.badge tone={:quiet}>{length(@checks.running)}</.badge>
          </h5>
          <ul class="grid gap-1">
            <.check_run_row :for={c <- @checks.running} check={c} />
          </ul>
        </div>

        <%!-- Passed checks: folded behind <.disclosure_button> --%>
        <div :if={@checks.passed != []} class="grid gap-1.5">
          <.disclosure_button
            id={"#{@id_prefix}-passed-btn-#{@group.id}"}
            controls={"#{@id_prefix}-passed-list-#{@group.id}"}
            sync={"##{@id_prefix}-pipe-passed-#{@group.id}"}
            display="grid"
            class="group -ml-2 justify-start"
          >
            <.icon
              name="hero-chevron-right-micro"
              class="size-3.5 text-icon transition-transform duration-(--o-dur-fast) group-aria-expanded:rotate-90"
            />
            <span>Passed</span>
            <.badge tone={:quiet}>{length(@checks.passed)}</.badge>
          </.disclosure_button>
          <ul
            id={"#{@id_prefix}-passed-list-#{@group.id}"}
            class="hidden gap-1"
          >
            <.check_run_row :for={c <- @checks.passed} check={c} />
          </ul>
        </div>

        <%!-- Advisory checks: folded behind <.disclosure_button> --%>
        <div :if={@checks.advisory != []} class="grid gap-1.5">
          <.disclosure_button
            id={"#{@id_prefix}-advisory-btn-#{@group.id}"}
            controls={"#{@id_prefix}-advisory-list-#{@group.id}"}
            display="grid"
            class="group -ml-2 justify-start"
          >
            <.icon
              name="hero-chevron-right-micro"
              class="size-3.5 text-icon transition-transform duration-(--o-dur-fast) group-aria-expanded:rotate-90"
            />
            <span>Advisory</span>
            <.badge tone={:quiet}>{length(@checks.advisory)}</.badge>
          </.disclosure_button>
          <ul
            id={"#{@id_prefix}-advisory-list-#{@group.id}"}
            class="hidden gap-1"
          >
            <.check_run_row :for={c <- @checks.advisory} check={c} />
          </ul>
        </div>
      </section>

      <%!-- Independent watchers section --%>
      <section
        id={"#{@id_prefix}-watchers-#{@group.id}"}
        class="grid min-w-0 grid-cols-1 gap-3 border-t border-line pt-4"
      >
        <div class="flex items-center justify-between gap-2">
          <h4 class="text-meta font-semibold text-graphite">Watching</h4>
          <.button
            :if={@on_add_watcher && @group[:down] != true}
            id={"#{@id_prefix}-add-watcher-#{@group.id}"}
            type="button"
            intent={:tertiary}
            size="xs"
            phx-click={@on_add_watcher}
            phx-value-repo={@group.repo_slug}
            phx-value-number={@group.pr_number}
            phx-value-machine={if(@group[:remote?], do: @group.instance)}
          >
            Add watcher
          </.button>
        </div>
        <ul class="grid min-w-0 grid-cols-1 gap-3">
          <.watcher_row
            :for={w <- @group.watchers}
            watcher={w}
            instance={if(match?([_, _ | _], tagged(@group)), do: w[:instance] || @group.instance)}
            on_edit_wake={if(PrWatchView.editable?(w), do: @on_edit_wake)}
            on_stop={if(w[:down] != true, do: @on_stop)}
            stopping?={{w.watch_id, :stop} in @asked}
            id_prefix={@id_prefix}
          />
        </ul>
      </section>

      <%!-- Freshness & expiry timestamps --%>
      <div
        :if={@group.last_succeeded_at || @group.next_check_at || @group.expires_at}
        id={"#{@id_prefix}-times-#{@group.id}"}
        class="grid gap-0.5 border-t border-line pt-4 text-caption text-graphite tabular-nums"
      >
        <p :if={@group.last_succeeded_at}>
          Checked {Stamp.at(@group.last_succeeded_at, @now)}
        </p>
        <p :if={@group.next_check_at}>
          Next check {Stamp.at(@group.next_check_at, @now)}
        </p>
        <p :if={@group.expires_at}>
          Watch ends {Stamp.stamp(@group.expires_at, @now)}
        </p>
      </div>
    </div>
    """
  end

  ## Independent Watcher Row

  @doc """
  One target's independent watch row inside the PR details drawer or Inspector:
  its own `<.agent_mark>`, clickable conversation link (removed if target is
  unavailable), trigger summary, and per-watch `Edit triggers` and `Stop watching`.
  """
  attr :watcher, :map, required: true
  attr :instance, :string, default: nil, doc: "its machine, when others watch it too"
  attr :on_edit_wake, :any, default: nil
  attr :on_stop, :any, default: nil
  attr :stopping?, :boolean, default: false
  attr :id_prefix, :string, default: "pr-detail"

  def watcher_row(assigns) do
    active? = assigns.watcher.watch.status == :active
    assigns = assign(assigns, active?: active?)

    ~H"""
    <li id={"#{@id_prefix}-watcher-#{@watcher.watch_id}"} class="grid min-w-0 grid-cols-1 gap-1">
      <div class="flex min-w-0 items-center justify-between gap-2">
        <.watcher_link watcher={@watcher} show_ref />
        <.instance_tag :if={@instance} name={@instance} />
        <.icon
          :if={@watcher.path}
          name="hero-chevron-right-micro"
          class="size-3.5 shrink-0 text-icon"
        />
      </div>
      <p class="pl-7 text-caption text-graphite">
        {@watcher.wakes_short}
      </p>
      <div
        :if={@active? && (@on_edit_wake || @on_stop)}
        class="flex flex-wrap items-center gap-2 pl-5"
      >
        <.button
          :if={@on_edit_wake}
          id={"#{@id_prefix}-edit-wake-#{@watcher.watch_id}"}
          type="button"
          size="xs"
          intent={:tertiary}
          phx-click={@on_edit_wake}
          phx-value-id={@watcher.watch_id}
        >
          Edit triggers
        </.button>
        <.button
          :if={@on_stop}
          id={"#{@id_prefix}-stop-#{@watcher.watch_id}"}
          type="button"
          size="xs"
          intent={:tertiary}
          disabled={@stopping?}
          phx-click={@on_stop}
          phx-value-id={@watcher.watch_id}
        >
          <.spinner :if={@stopping?} />
          {if @stopping?, do: "Stopping", else: "Stop watching"}
        </.button>
      </div>
    </li>
    """
  end

  # The machines a row names: none for one of this machine alone.
  defp tagged(%{remote?: true, machines: names}), do: names
  defp tagged(%{machines: [_, _ | _] = names}), do: names
  defp tagged(_here), do: []

  attr :watcher, :map, required: true
  attr :show_ref, :boolean, default: false

  defp watcher_link(assigns) do
    ~H"""
    <%= if @watcher.path do %>
      <.link
        navigate={@watcher.path}
        class="group flex min-w-0 flex-1 items-center gap-2 overflow-hidden text-meta font-medium text-ink hover:underline"
      >
        <span class="shrink-0"><.agent_mark mark={@watcher.mark} size={20} /></span>
        <span class="min-w-0 truncate">{@watcher.name}</span>
        <span
          :if={@show_ref && @watcher[:ref] && @watcher.ref != @watcher.name}
          class="min-w-0 shrink truncate font-mono text-caption text-graphite"
        >
          {@watcher.ref}
        </span>
      </.link>
    <% else %>
      <span class="flex min-w-0 flex-1 items-center gap-2 overflow-hidden text-meta text-graphite">
        <span :if={@watcher.mark} class="shrink-0">
          <.agent_mark mark={@watcher.mark} size={20} />
        </span>
        <span class="min-w-0 truncate">{@watcher.name}</span>
      </span>
    <% end %>
    """
  end

  ## Check Run Row (full-width link or identical plain-text alignment)

  attr :check, :map, required: true

  defp check_run_row(assigns) do
    state =
      case assigns.check.state do
        "failure" -> :failed
        "success" -> :passed
        _ -> :running
      end

    assigns = assign(assigns, state: state)

    ~H"""
    <li class="min-w-0">
      <%= if @check.url do %>
        <a
          href={@check.url}
          target="_blank"
          rel="noopener noreferrer"
          class="flex min-w-0 items-start gap-2 rounded-sm px-1.5 py-1.5 -mx-1.5 text-meta text-ink transition-colors duration-(--o-dur-fast) hover:bg-hover max-desk:min-h-(--o-hit) max-desk:items-center"
        >
          <span class="mt-0.5 shrink-0 max-desk:mt-0"><.check_glyph state={@state} /></span>
          <span class="min-w-0 flex-1 wrap-anywhere">{@check.name}</span>
          <.icon
            name="hero-arrow-top-right-on-square-micro"
            class="mt-0.5 size-3.5 shrink-0 text-icon max-desk:mt-0"
          />
        </a>
      <% else %>
        <div class="flex min-w-0 items-start gap-2 px-1.5 py-1.5 -mx-1.5 text-meta text-ink max-desk:min-h-(--o-hit) max-desk:items-center">
          <span class="mt-0.5 shrink-0 max-desk:mt-0"><.check_glyph state={@state} /></span>
          <span class="min-w-0 flex-1 wrap-anywhere">{@check.name}</span>
        </div>
      <% end %>
    </li>
    """
  end

  ## Shared Wake Triggers Checklist

  @doc """
  Shared `wake_on` trigger checklist used by both `watch_pr_sheet/1` and
  `wake_on_sheet/1`, with honest terminal-wake copy beneath.
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :selected, :list, required: true
  attr :target_kind, :atom, default: nil
  attr :target_name, :string, default: nil

  def wake_options_list(assigns) do
    assigns =
      assign(assigns,
        options: PrWatchView.wake_options(),
        terminal_copy:
          PrWatchView.terminal_wake_copy(
            assigns.target_kind,
            assigns.target_name,
            assigns.selected
          )
      )

    ~H"""
    <div class="grid gap-2">
      <.radio_list id={@id} legend="Wake when">
        <.radio_card
          :for={opt <- @options}
          id={"#{@id}-#{opt.value}"}
          name={@name}
          value={opt.value}
          label={opt.label}
          checked={opt.value in @selected}
          multiple
          in_list
        />
      </.radio_list>
      <p id={"#{@id}-terminal-copy"} class="text-caption text-graphite">
        {@terminal_copy}
      </p>
    </div>
    """
  end

  ## Watch PR Sheet (Anchored Panel Popover on Desk, Large Sheet on Phone)

  @doc """
  Anchored Watch PR sheet (`<.sheet desk={:popover} width={:panel}>`) with:
    * `<.segmented>` mode switch (`GitHub link` | `Repository and number`),
      or fixed PR summary when adding a second watcher to an existing PR.
    * `<.picker>` for tracked repositories and complete eligible wake targets
      (explicit choice on `/prs`, never silently swapping targets).
    * Shared `<.wake_options_list>` with honest terminal-wake copy.
    * `LeaveGuard` on unsaved inputs and `Renew watch` button when renewing.
  """
  attr :sheet, :map, required: true
  attr :close, :any, default: "close_watch_sheet"
  attr :anchor, :string, default: "#pr-watch-new"
  attr :desk, :atom, default: :popover, values: [:popover, :dialog]
  attr :target, :any, default: nil

  def watch_pr_sheet(assigns) do
    sheet = assigns.sheet
    params = sheet.params
    mode = sheet[:mode] || "link"
    locked_pr? = sheet[:locked_pr?] == true
    renew? = sheet[:renew?] == true
    selected_target = Enum.find(sheet.targets, &(&1.value == params["target"]))
    target_kind = selected_target && selected_target.target_kind
    target_name = selected_target && selected_target.label

    assigns =
      assign(assigns,
        params: params,
        mode: mode,
        locked_pr?: locked_pr?,
        renew?: renew?,
        target_kind: target_kind,
        target_name: target_name,
        focus_selector:
          cond do
            locked_pr? -> "#watch-pr-target"
            mode == "repo" -> "#watch-pr-number"
            true -> "#watch-pr-url"
          end
      )

    ~H"""
    <.sheet
      id="watch-pr-sheet"
      close={@close}
      desk={@desk}
      width={:panel}
      anchor={if(@desk == :dialog, do: nil, else: @anchor)}
      follow={@desk != :dialog and @anchor != nil}
      detents={[:large]}
      pad={false}
      focus={@focus_selector}
      class="text-left"
      role="dialog"
      aria-labelledby="watch-pr-sheet-title"
    >
      <.form
        for={to_form(@params, as: "watch")}
        id="watch-pr-form"
        phx-hook="LeaveGuard"
        data-leave="Leave without starting this pull request watch?"
        phx-change="validate_watch"
        phx-submit="save_watch"
        phx-target={@target}
        class="flex min-h-0 flex-1 flex-col"
      >
        <header class="flex shrink-0 items-center gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
          <h2 id="watch-pr-sheet-title" class="min-w-0 flex-1 text-body font-semibold text-ink">
            {if(@renew?, do: "Renew pull request watch", else: "Watch pull request")}
          </h2>
          <.icon_button
            id="watch-pr-sheet-close"
            icon="hero-x-mark"
            label="Close"
            phx-click={@close}
            class="-my-2 -mr-2"
          />
        </header>

        <div
          id="watch-pr-sheet-body"
          class="grid min-h-0 min-w-0 flex-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 pt-4 pb-6"
        >
          <input type="hidden" name="watch[wake_on_present]" value="1" />
          <input type="hidden" name="watch[mode]" value={@mode} />

          <%= if @locked_pr? do %>
            <input type="hidden" name="watch[repo]" value={@params["repo"]} />
            <input type="hidden" name="watch[number]" value={@params["number"]} />
            <p class="font-mono text-meta font-semibold text-ink">
              {@params["repo"]} #{@params["number"]}
            </p>
          <% else %>
            <.segmented
              :if={!@sheet[:link_only?]}
              id="watch-pr-mode"
              label="Pull request input"
              value={@mode}
              name="mode"
              on_pick="watch_mode"
              phx-target={@target}
              size="sm"
              options={[
                %{value: "link", label: "GitHub link"},
                %{value: "repo", label: "Repository and number"}
              ]}
            />

            <%= if @mode == "link" do %>
              <div class="grid gap-1.5">
                <.input
                  id="watch-pr-url"
                  name="watch[pr_url]"
                  label="Pull request link"
                  placeholder="https://github.com/owner/repo/pull/641"
                  value={@params["pr_url"]}
                  data-saved=""
                  autocomplete="off"
                />
                <p
                  :if={@sheet[:resolved_ref]}
                  id="watch-pr-resolved-ref"
                  class="font-mono text-caption text-graphite"
                >
                  {@sheet.resolved_ref}
                </p>
              </div>
            <% else %>
              <div class="grid gap-3">
                <.picker
                  :if={@sheet.repos != []}
                  id="watch-pr-repo"
                  name="watch[repo]"
                  label="Repository"
                  prompt="Choose a repository"
                  value={@params["repo"]}
                  saved={@sheet[:initial_repo] || ""}
                  options={
                    Enum.map(@sheet.repos, fn r ->
                      %{value: r.slug, label: r.slug, domain: r.domain, project: r.project_name}
                    end)
                  }
                >
                  <:option :let={opt}>
                    <span class="flex min-w-0 flex-1 items-center gap-2">
                      <span class="min-w-0 flex-1 truncate">{opt.label}</span>
                      <.domain_tag :if={opt[:domain]} domain={opt.domain} />
                    </span>
                  </:option>
                </.picker>

                <.input
                  id="watch-pr-number"
                  name="watch[number]"
                  type="number"
                  min="1"
                  label="Pull request number"
                  value={@params["number"]}
                  data-saved=""
                  autocomplete="off"
                />
              </div>
            <% end %>
          <% end %>

          <div class="grid gap-2 border-t border-line pt-3">
            <OnticWeb.Components.ScheduleComponents.machine_pick
              :if={@sheet[:machines]}
              id="watch"
              value={@sheet.machine}
              machines={@sheet.machines}
            />
            <p :if={@sheet[:note]} id="watch-pr-note" class="text-caption text-graphite">
              {@sheet.note}
            </p>
            <%= if @sheet.targets != [] do %>
              <.picker
                id="watch-pr-target"
                name="watch[target]"
                label="Who should wake?"
                prompt="Choose who should wake"
                value={@params["target"]}
                saved={@sheet[:initial_target] || ""}
                options={@sheet.targets}
              >
                <:option :let={opt}>
                  <span class="flex min-w-0 flex-1 items-center gap-2">
                    <.agent_mark :if={opt[:mark]} mark={opt.mark} size={20} />
                    <span class="min-w-0 flex-1 truncate">{opt.label}</span>
                    <span :if={opt[:kind_label]} class="shrink-0 text-caption text-graphite">
                      {opt.kind_label}
                    </span>
                  </span>
                </:option>
              </.picker>
            <% else %>
              <p :if={!@sheet[:note]} class="text-meta text-graphite">
                No agent, thread or worker is available for this repository yet.
              </p>
            <% end %>

            <.refusal :if={@sheet[:target_cleared_reason]} id="watch-pr-target-cleared">
              {@sheet.target_cleared_reason}
            </.refusal>
          </div>

          <div class="border-t border-line pt-3">
            <.wake_options_list
              id="watch-pr-wakes"
              name="watch[wake_on][]"
              selected={@sheet.wake_on}
              target_kind={@target_kind}
              target_name={@target_name}
            />
          </div>

          <p class="text-caption text-graphite">Watching lasts 30 days.</p>

          <.refusal :if={@sheet.error} id="watch-pr-refusal">
            {@sheet.error}
          </.refusal>
        </div>

        <footer class="flex shrink-0 items-center justify-end gap-2 border-t border-line px-4 py-3 pb-safe-sheet">
          <.button
            id="watch-pr-cancel"
            type="button"
            intent={:tertiary}
            phx-click={@close}
          >
            Cancel
          </.button>
          <.button
            id="watch-pr-submit"
            type="submit"
            intent={:primary}
            disabled={@sheet.targets == []}
            phx-disable-with="Starting"
          >
            {if(@renew?, do: "Renew watch", else: "Watch PR")}
          </.button>
        </footer>
      </.form>
    </.sheet>
    """
  end

  ## Edit Wake Settings Sheet

  @doc """
  Sheet for editing one watch's `wake_on` triggers in place (`#wake-on-sheet`),
  reusing `wake_options_list/1` with `Restore defaults` and honest empty copy.
  """
  attr :sheet, :map, required: true
  attr :close, :string, default: "close_wake_sheet"
  attr :saving?, :boolean, default: false, doc: "the watch's machine did not answer yet"

  def wake_on_sheet(assigns) do
    ~H"""
    <.sheet
      id="wake-on-sheet"
      close={@close}
      desk={:popover}
      width={:panel}
      detents={[:medium, :large]}
      pad={false}
      role="dialog"
      aria-labelledby="wake-on-sheet-title"
    >
      <.form
        for={to_form(%{}, as: nil)}
        id="wake-on-form"
        phx-change="validate_wake_on"
        phx-submit="save_wake_on"
        class="flex min-h-0 flex-1 flex-col"
      >
        <header class="flex shrink-0 items-center gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
          <div class="min-w-0 flex-1">
            <h2 id="wake-on-sheet-title" class="truncate text-body font-semibold text-ink">
              Wake {@sheet.target_name}
            </h2>
            <p class="truncate font-mono text-caption text-graphite">
              {@sheet.ref}
            </p>
          </div>
          <.icon_button
            id="wake-on-sheet-close"
            icon="hero-x-mark"
            label="Close"
            phx-click={@close}
            class="-my-2 -mr-2"
          />
        </header>

        <div
          id="wake-on-sheet-body"
          class="grid min-h-0 min-w-0 flex-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 pt-4 pb-6"
        >
          <input type="hidden" name="watch_id" value={@sheet.watch_id} />
          <input type="hidden" name="wake_on_present" value="1" />

          <.wake_options_list
            id="edit-wake-on"
            name="wake_on[]"
            selected={@sheet.wake_on}
            target_kind={@sheet.target_kind}
            target_name={@sheet.target_name}
          />

          <.refusal :if={@sheet.error} id="wake-on-refusal">
            {@sheet.error}
          </.refusal>
        </div>

        <footer class="flex shrink-0 items-center justify-between gap-2 border-t border-line px-4 py-3 pb-safe-sheet">
          <.button
            id="wake-on-restore-defaults"
            type="button"
            intent={:tertiary}
            size="sm"
            phx-click="restore_wake_defaults"
          >
            Restore defaults
          </.button>
          <div class="flex items-center gap-2">
            <.button
              id="wake-on-cancel"
              type="button"
              intent={:tertiary}
              phx-click={@close}
            >
              Cancel
            </.button>
            <.button
              id="wake-on-save"
              type="submit"
              intent={:primary}
              disabled={@saving?}
              phx-disable-with="Saving"
            >
              <.spinner :if={@saving?} />
              {if @saving?, do: "Saving", else: "Save"}
            </.button>
          </div>
        </footer>
      </.form>
    </.sheet>
    """
  end

  ## Quiet GitHub Usage Disclosure (bottom of /prs)

  @doc """
  Quiet bottom disclosure displaying per-account GitHub GraphQL API usage
  through `<.meter>` with points consumed and reset time. Hidden when no
  focused account has telemetry.
  """
  attr :rate_limits, :list, required: true
  attr :now, DateTime, required: true

  def github_usage_disclosure(assigns) do
    ~H"""
    <section
      :if={@rate_limits != []}
      id="prs-github-usage"
      class="mt-8 border-t border-line pt-4"
    >
      <.disclosure_button
        id="prs-github-usage-toggle"
        controls="prs-github-usage-panel"
        display="grid"
        class="-ml-2 justify-start"
      >
        <span>GitHub usage</span>
        <.icon name="hero-chevron-down-micro" class="size-3.5 text-icon" />
      </.disclosure_button>

      <div id="prs-github-usage-panel" class="mt-3 hidden gap-3">
        <%= for {account, info} <- @rate_limits do %>
          <% limit = max(info.limit || 5000, 1) %>
          <% remaining = max(info.remaining || 0, 0) %>
          <% used = max(limit - remaining, 0) %>
          <% pct = Float.round(used * 100 / limit, 1) %>
          <% tone =
            cond do
              remaining <= 0 -> :stuck
              pct >= 80 -> :ink
              true -> :quiet
            end %>
          <div
            id={"prs-usage-" <> account}
            class="grid max-w-sm gap-1.5"
          >
            <div class="flex items-baseline justify-between gap-2 text-meta tabular-nums">
              <span class="font-medium text-ink">{account}</span>
              <span class="text-caption text-graphite">
                {format_int(used)} of {format_int(limit)} points used
              </span>
            </div>
            <.meter
              id={"prs-usage-meter-" <> account}
              label={"#{account} GitHub API usage"}
              value={pct}
              tone={tone}
            />
            <p :if={info.reset_at} class="text-caption text-graphite tabular-nums">
              Resets at {Stamp.stamp(info.reset_at, @now)}
            </p>
          </div>
        <% end %>
      </div>
    </section>
    """
  end

  attr :group, :map, required: true
  attr :class, :string, required: true

  # The title leaves Ontic for GitHub, so it wears the mark of such a link and shows its address
  # on hover and focus, as in a reply (app.css, `.md-url-icon`). A long title is cut, never the mark.
  defp title_link(assigns) do
    ~H"""
    <a
      href={@group.href}
      target="_blank"
      rel="noopener noreferrer"
      class={["flex min-w-0 items-start font-semibold text-ink hover:underline", @class]}
    >
      <span class="line-clamp-2 min-w-0 wrap-anywhere">{@group.title}</span>
      <span
        class="hero-arrow-top-right-on-square-micro md-url-icon mt-0.5 shrink-0"
        aria-hidden="true"
      >
      </span>
    </a>
    """
  end

  ## Helpers

  defp format_int(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.chunk_every(3)
    |> Enum.map_join(",", &Enum.join/1)
    |> String.reverse()
  end

  defp format_int(_), do: "0"
end
