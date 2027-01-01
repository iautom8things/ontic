defmodule OnticWeb.Components.HomeOpsComponents do
  @moduledoc """
  Calm command-center operational components for Home (`/`):

    * `live_ops_strip/1` - Live Operations strip (`#home-live-ops`) placed above
      `#home-lead`, aligned to the lane's left text edge. Collapses to a quiet
      one-line summary when nothing is running, and pulses only while an agent,
      a worker or a flow runs.
    * `fleet_health_pills/1` - Compact, quiet `<.instance_tag>` pills for local and
      peer hosts with status lamps and active worker/flow counts, linking to
      `/instances?tab=machines`.
    * `batch_triage_controls/1` - One-click safe batch buttons inside
      `#waiting-on-you` for non-irreversible items only, shown only when an
      eligible group has more than one item.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [badge: 1]

  alias Ontic.Attention.Row
  alias Ontic.Stamp
  alias OnticWeb.ThreadComponents

  @doc """
  Home's Live Operations strip (`#home-live-ops`): Row 1 shows live counters
  with quiet badges (or collapses to `"No agent runs · N timers set"` when
  nothing is running), and Row 2 shows fleet host health pills.
  """
  attr :ops, :map, required: true
  attr :working, :integer, required: true, doc: "how many of Your agents work now"
  attr :now, :any, required: true
  attr :class, :any, default: nil

  def live_ops_strip(assigns) do
    ops = assigns.ops
    quiet? = ops.quiet? and assigns.working == 0

    assigns =
      assign(assigns,
        quiet?: quiet?,
        runs?: assigns.working > 0 or ops.running?,
        show_fleet?: length(assigns.ops.hosts) > 1 or not quiet?
      )

    ~H"""
    <section
      id="home-live-ops"
      aria-label="Live operations"
      data-quiet={to_string(@quiet?)}
      class={[
        "w-full min-w-0 max-w-(--o-layout-object) overflow-hidden desk:rounded-obj desk:border desk:border-line desk:bg-raised",
        @class
      ]}
    >
      <%= if @quiet? do %>
        <div
          id="live-ops-quiet"
          class="o-edge-fade flex min-w-0 flex-nowrap items-center gap-x-2 overflow-x-auto overscroll-x-contain py-1 text-meta text-graphite desk:flex-wrap desk:gap-y-1 desk:overflow-visible desk:px-3.5 desk:py-2"
        >
          <i
            aria-hidden="true"
            class="size-1.75 shrink-0 rounded-round ring-1 ring-graphite ring-inset"
          >
          </i>
          <span class="shrink-0 whitespace-nowrap font-medium text-ink-2">No agent runs</span>
          <span aria-hidden="true" class="shrink-0">·</span>
          <.link
            id="live-ops-watches"
            navigate="/schedules"
            class="inline-flex min-h-(--o-hit) shrink-0 items-center gap-1.5 rounded-sm whitespace-nowrap text-graphite transition-colors duration-(--o-dur-fast) hover:text-ink hover:underline desk:min-h-(--o-control-sm)"
          >
            <span>{watches_armed(@ops.active_watches.count)}{here(tl(@ops.hosts) != [])}</span>
            <span
              :if={@ops.active_watches.next_wake_at}
              id="live-ops-next-wake"
              class="text-caption"
            >
              · next {Stamp.stamp(@ops.active_watches.next_wake_at, @now)} (<ThreadComponents.clock
                id="live-ops-wake-countdown"
                until={@ops.active_watches.next_wake_at}
              />)
            </span>
          </.link>
        </div>
      <% else %>
        <div
          id="live-ops-counters"
          class="o-edge-fade flex min-w-0 flex-nowrap items-center gap-x-1 overflow-x-auto overscroll-x-contain py-1 desk:flex-wrap desk:gap-y-1 desk:overflow-visible desk:px-3 desk:py-2"
        >
          <span
            :if={!@runs?}
            id="live-ops-idle"
            class="inline-flex shrink-0 items-center gap-1.5 pr-1.5 text-caption font-medium whitespace-nowrap text-ink-2"
          >
            <i
              aria-hidden="true"
              class="size-1.75 shrink-0 rounded-round ring-1 ring-graphite ring-inset"
            >
            </i>
            {if @ops.running_workers.count > 0 or @ops.active_flows.count > 0,
              do: "Waiting",
              else: "No agent runs"}
          </span>
          <span
            :if={@runs?}
            class="inline-flex shrink-0 items-center gap-1.5 pr-1.5 text-caption font-semibold whitespace-nowrap text-live-ink"
            aria-hidden="true"
          >
            <i class="o-live-dot size-2 shrink-0 rounded-round bg-live shadow-glow-live"></i> Live
          </span>
          <.counter_link
            id="live-ops-agents"
            href="#your-agents"
            label="Working agents"
            count={@working}
          />
          <.counter_link
            id="live-ops-flows"
            navigate="/workers"
            label="Active flows"
            count={@ops.active_flows.count}
          />
          <.counter_link
            id="live-ops-workers"
            navigate="/workers"
            label="Running workers"
            count={@ops.running_workers.count}
          />
          <.link id="live-ops-prs" navigate="/prs" class={counter_link_class()}>
            <span>Watched PRs</span>
            <.badge tone={:quiet}>{@ops.watched_prs.count}</.badge>
            <span
              :if={@ops.watched_prs.failing > 0}
              id="live-ops-prs-failing"
              class="inline-flex items-center gap-0.5 text-caption font-semibold text-stuck-ink"
            >
              <.icon name="hero-x-mark-micro" class="size-3.5 shrink-0" />
              {@ops.watched_prs.failing} failing
            </span>
          </.link>
          <.link id="live-ops-watches" navigate="/schedules" class={counter_link_class()}>
            <span>Active timers{here(tl(@ops.hosts) != [])}</span>
            <.badge tone={:quiet}>{@ops.active_watches.count}</.badge>
            <span
              :if={@ops.active_watches.next_wake_at}
              id="live-ops-next-wake"
              class="text-caption text-graphite"
            >
              · {Stamp.stamp(@ops.active_watches.next_wake_at, @now)} (<ThreadComponents.clock
                id="live-ops-wake-countdown"
                until={@ops.active_watches.next_wake_at}
              />)
            </span>
          </.link>
        </div>
      <% end %>
      <.fleet_health_pills :if={@show_fleet?} hosts={@ops.hosts} />
    </section>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :count, :integer, required: true
  attr :rest, :global, include: ~w(navigate href)

  # On the phone a counter at zero steps aside, so the strip holds what runs.
  defp counter_link(assigns) do
    ~H"""
    <.link
      id={@id}
      class={[counter_link_class(), @count == 0 && "max-desk:hidden"]}
      {@rest}
    >
      <span>{@label}</span>
      <.badge tone={:quiet}>{@count}</.badge>
    </.link>
    """
  end

  defp counter_link_class do
    "inline-flex min-h-(--o-hit) shrink-0 items-center gap-1.5 rounded-md px-2 text-meta font-medium whitespace-nowrap text-ink-2 transition-colors duration-(--o-dur-fast) hover:bg-hover hover:text-ink desk:min-h-(--o-control-sm)"
  end

  @doc """
  Row 2 of `#home-live-ops`: compact `<.instance_tag>` pills for local and peer
  hosts showing online/degraded/offline lamps and active worker/flow counts.
  """
  attr :hosts, :list, required: true

  def fleet_health_pills(assigns) do
    ~H"""
    <div
      id="live-ops-fleet"
      aria-label="Fleet health"
      class="o-edge-fade flex min-w-0 flex-nowrap items-center gap-1.5 overflow-x-auto overscroll-x-contain border-line py-1 max-desk:-ml-1.5 desk:flex-wrap desk:overflow-visible desk:border-t desk:px-3 desk:py-1.5"
    >
      <.link
        :for={host <- @hosts}
        id={"live-ops-host-" <> Row.dom_id([host.name])}
        navigate={host.path}
        data-host={host.name}
        data-status={host.status}
        aria-label={host_aria_label(host)}
        class="inline-flex min-h-(--o-hit) max-w-full shrink-0 items-center gap-1.5 rounded-md px-1.5 text-caption whitespace-nowrap text-ink-2 transition-colors duration-(--o-dur-fast) hover:bg-hover hover:text-ink desk:min-h-(--o-control-sm)"
      >
        <.host_lamp status={host.status} />
        <.instance_tag name={host.name} variant={:pill} />
        <span
          :if={host.status == :online && host_activity(host)}
          class="tabular-nums text-graphite"
        >
          {host_activity(host)}
        </span>
        <span :if={host.status == :degraded} class="font-medium text-turn-ink">
          {if host[:database_down?], do: "Database down", else: "Degraded"}
        </span>
        <span :if={host.status == :offline} class="text-graphite">
          {if host[:restarting?], do: "Restarting", else: "Offline"}
        </span>
      </.link>
    </div>
    """
  end

  attr :status, :atom, required: true

  defp host_lamp(%{status: :online} = assigns) do
    ~H"""
    <i aria-hidden="true" class="size-1.75 shrink-0 rounded-round bg-live"></i>
    """
  end

  defp host_lamp(%{status: :degraded} = assigns) do
    ~H"""
    <i aria-hidden="true" class="size-2 shrink-0 rotate-45 rounded-2xs border-[1.5px] border-turn-ink">
    </i>
    """
  end

  defp host_lamp(assigns) do
    ~H"""
    <i aria-hidden="true" class="size-1.75 shrink-0 rounded-round ring-1 ring-graphite ring-inset">
    </i>
    """
  end

  @doc """
  Safe one-click batch triage controls rendered inside `#waiting-on-you` when
  eligible non-irreversible item groups have more than one item.
  """
  attr :thumbs_up_count, :integer, default: 0
  attr :ack_count, :integer, default: 0
  attr :stale_count, :integer, default: 0
  attr :show_stale?, :boolean, default: false

  attr :kept, :list,
    default: nil,
    doc: "the buttons that stand whatever their count, while an answered card keeps its place"

  attr :older, :list, default: [], doc: "the linked machines that can't clear old items from here"

  def batch_triage_controls(assigns) do
    %{thumbs_up_count: thumbs, ack_count: ack, stale_count: stale} = assigns

    shown =
      assigns.kept ||
        for {key, true} <- [
              thumbs_up: thumbs > 1,
              ack: ack > 1,
              stale: assigns.show_stale? and stale > 1
            ],
            do: key

    assigns = assign(assigns, :shown, shown)

    ~H"""
    <div
      :if={@shown != []}
      id="waiting-batch-controls"
      class="flex flex-wrap items-center gap-2 border-b border-line px-4 py-2"
    >
      <.button
        :if={:thumbs_up in @shown}
        id="att-batch-thumbs"
        type="button"
        disabled={@thumbs_up_count == 0}
        size="sm"
        intent={:secondary}
        phx-click="att_batch_thumbs"
      >
        <.icon name="hero-hand-thumb-up-mini" class="size-4" /> Thumbs up all {@thumbs_up_count}
      </.button>
      <.button
        :if={:ack in @shown}
        id="att-batch-ack"
        type="button"
        disabled={@ack_count == 0}
        size="sm"
        intent={:tertiary}
        phx-click="att_batch_ack"
      >
        <.icon name="hero-check-mini" class="size-4" /> Mark {@ack_count} handled
      </.button>
      <.button
        :if={@show_stale? and :stale in @shown}
        id="att-batch-stale"
        type="button"
        disabled={@stale_count == 0}
        size="sm"
        intent={:tertiary}
        phx-click="att_batch_stale"
      >
        Clear {@stale_count} stale
      </.button>
      <.clears_older :if={@show_stale? and :stale in @shown} machines={@older} />
    </div>
    """
  end

  @doc "Which linked machines keep their old items, since their Ontic does not take Clear stale."
  attr :machines, :list, required: true

  def clears_older(assigns) do
    ~H"""
    <p :if={@machines != []} id="batch-stale-older" class="text-meta text-graphite">
      {Enum.join(@machines, " and ")} {if tl(@machines) == [], do: "needs", else: "need"} an update before their old items can be cleared here.
    </p>
    """
  end

  @doc "What a count of this machine alone ends with while linked machines stand beside it."
  @spec here(boolean()) :: String.t()
  def here(true), do: " here"
  def here(false), do: ""

  defp watches_armed(1), do: "1 timer set"
  defp watches_armed(n), do: "#{n} timers set"

  defp host_activity(%{workers: w, flows: f}) when w > 0 and f > 0,
    do: "#{plural(w, "worker")} · #{plural(f, "flow")}"

  defp host_activity(%{workers: w}) when w > 0, do: plural(w, "worker")
  defp host_activity(%{flows: f}) when f > 0, do: plural(f, "flow")
  defp host_activity(_host), do: nil

  defp host_aria_label(host) do
    status =
      case host do
        %{database_down?: true} -> "database down"
        %{restarting?: true} -> "restarting"
        %{status: :online} -> "online"
        %{status: :degraded} -> "degraded"
        _ -> "offline"
      end

    case host.status == :online && host_activity(host) do
      text when is_binary(text) -> "#{host.name}, #{status}, #{text}"
      _ -> "#{host.name}, #{status}"
    end
  end

  defp plural(1, noun), do: "1 #{noun}"
  defp plural(n, noun), do: "#{n} #{noun}s"
end
