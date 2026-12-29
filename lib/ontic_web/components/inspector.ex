defmodule OnticWeb.Inspector do
  @moduledoc "The thread inspector's navigation and usage windows."
  use OnticWeb, :html

  alias Ontic.Logins
  alias Ontic.Usage.Pace

  attr :tab, :string, required: true

  attr :close, :any, default: "close_inspector"
  attr :close_id, :string, default: "inspector-close"

  attr :phone_tabs_only, :boolean,
    default: false,
    doc: "on the phone the tabs head the sheet and the title row is for screen readers"

  attr :back, :map,
    default: nil,
    doc:
      "a detail pushed inside the sheet, %{label, event}: on the phone its Back takes the tabs' place"

  attr :only, :list,
    default: nil,
    doc: "the values of the tabs to draw, for a linked machine that answers only some"

  def tabs(assigns) do
    # Four tabs (Activity | Ledger | Context | Usage) staying within STYLE.md's
    # 2-5 segmented cap. Activity uses value "evidence" so existing evidence
    # links and shortcuts land on the Activity tab seamlessly.
    selected =
      case assigns.tab do
        tab when tab in ~w(work evidence artifacts) -> "evidence"
        "ledger" -> "ledger"
        "context" -> "context"
        _ -> "usage"
      end

    assigns = assign(assigns, :selected, selected)

    ~H"""
    <%!-- On the phone the sheet's head is its grab bar and tabs
         (docs/design/STYLE.md, Phone sheets); its Close shows when focus
         reaches it, and a drag down, a tap outside or Back closes it. --%>
    <div class={[
      "flex shrink-0 items-center justify-between px-3",
      @phone_tabs_only && "max-desk:not-focus-within:sr-only"
    ]}>
      <h2 id="inspector-title" class="text-body font-semibold">Inspector</h2>
      <span :if={@tab in ~w(evidence work)} id="evidence-jump" class="ml-auto" />
      <.icon_button id={@close_id} label="Close" icon="hero-x-mark" phx-click={@close} />
    </div>
    <div
      :if={@back}
      id="inspector-back-row"
      data-sheet-step
      class="flex shrink-0 items-center px-1 desk:hidden"
    >
      <.button
        id="inspector-back"
        intent={:tertiary}
        size="sm"
        phx-click={@back.event}
        data-sheet-back
      >
        <.icon name="hero-chevron-left" class="size-4" /> {@back.label}
      </.button>
    </div>
    <div class={["shrink-0 p-2", @back && "max-desk:hidden"]}>
      <.segmented
        id="inspector-tabs"
        label="Inspector"
        size="sm"
        value={@selected}
        name="tab"
        on_pick="inspect_tab"
        options={for o <- tab_options(), @only == nil or o.value in @only, do: o}
      />
    </div>
    """
  end

  @doc """
  Inspector's stand-in on the phone (docs/design/STYLE.md, Phone sheets):
  the tabs with none current over Loading, which shows from the tap until
  the server renders Inspector in its place. It reads no assigns.
  """
  def opening(assigns) do
    ~H"""
    <div class="shrink-0 p-2" inert>
      <.segmented
        id="inspector-opening-tabs"
        label="Inspector"
        size="sm"
        value={nil}
        name="tab"
        options={for o <- tab_options(), do: %{o | value: String.downcase(o.label)}}
      />
    </div>
    <div
      id="inspector-opening-loading"
      role="status"
      class="flex items-center gap-2 border-b border-line px-4 py-2 text-meta text-graphite"
    >
      <.spinner size="sm" /> Loading
    </div>
    """
  end

  defp tab_options,
    do: [
      %{label: "Activity", value: "evidence"},
      %{label: "Ledger", value: "ledger"},
      %{label: "Context", value: "context"},
      %{label: "Usage", value: "usage"}
    ]

  defp options(labels), do: Enum.map(labels, &%{label: &1, value: String.downcase(&1)})

  attr :profiles, :list, required: true
  attr :pin, :string, default: nil
  attr :selected, :string, default: nil
  attr :reveal, :integer, default: 0

  attr :now, :any, required: true

  def usage(assigns) do
    ~H"""
    <div data-reveal-scope class="grid min-w-0 content-start gap-3 overflow-y-auto px-3 pb-safe-sheet">
      <.segmented
        :if={@pin}
        id="usage-domain"
        label="Usage domain"
        size="sm"
        value={@pin}
        name="pin"
        on_pick="usage_domain"
        options={[%{value: "auto", label: "Follow thread"} | options(~w(Personal Work All))]}
      />
      <.empty_state :if={@profiles == []} id="usage-empty" icon="hero-chart-pie">
        No limits reported for this domain.
      </.empty_state>
      <section
        :for={profile <- @profiles}
        id={"profile-" <> key(profile)}
        aria-current={key(profile) == @selected && "true"}
        class={[current_bar(:row), "grid min-w-0 gap-2 px-2 py-1 text-meta text-graphite"]}
      >
        <.reveal
          :if={key(profile) == @selected}
          id="usage-reveal"
          target={"profile-" <> key(profile)}
          key={"#{@selected}-#{@reveal}"}
        />
        <h3 class="flex items-center gap-2 text-body font-semibold text-ink">
          <.harness_mark harness={profile.harness} class="size-4" />
          <span class="min-w-0 truncate" title={name(profile)}>{name(profile)}</span>
          <.domain_tag
            :if={profile.domain}
            domain={profile.domain}
            class="ml-auto shrink-0 text-caption"
          />
        </h3>
        <p :if={profile[:account]} class="wrap-anywhere">{profile.account}</p>
        <p :if={signed_in(profile)} data-signed-in class="wrap-anywhere">{signed_in(profile)}</p>
        <% limits = Ontic.Usage.visible_limits(profile) %>
        <% credits = Ontic.Usage.credits(profile) %>
        <p :if={profile.error}>Unavailable</p>
        <p :if={is_nil(profile.error) and limits == [] and credits == []}>
          {Ontic.Agents.Presence.word(:idle)}
        </p>
        <.usage_window
          :for={{w, i} <- Enum.with_index(limits)}
          id={"usage-#{key(profile)}-#{i}"}
          w={w}
          now={@now}
          divider={i > 0 and i == length(profile.windows)}
        />
        <p :for={credit <- credits} class="wrap-anywhere tabular-nums">
          Extra credits{if credit.state == :blocked, do: " · Blocked"}{if credit.detail != "",
            do: " · " <> credit.detail}
        </p>
      </section>
      <%!-- The Usage page holds this machine's numbers alone. --%>
      <.button
        :if={not Enum.any?(@profiles, & &1[:machine])}
        navigate="/usage"
        id="inspector-usage-link"
      >
        Open Usage
      </.button>
    </div>
    """
  end

  # Said once more than one place, or another machine, is behind the numbers.
  defp signed_in(%{signed_in: [_ | _] = places} = profile) do
    if profile[:machine] || length(places) > 1,
      do: "Signed in on " <> Enum.map_join(places, ", ", &"#{&1.machine} as #{&1.profile}")
  end

  defp signed_in(_profile), do: nil

  defp usage_window(%{w: w} = assigns) do
    label =
      cond do
        w.limit == "default" -> w.window
        String.downcase(to_string(w.limit)) == String.downcase(to_string(w.window)) -> w.window
        true -> w.limit <> " · " <> w.window
      end

    assigns =
      assign(assigns, label: label, status: Pace.status_words(w), used: Pace.percent(w) || 100)

    ~H"""
    <div
      class={["grid min-w-0 gap-1 tabular-nums", @divider && "border-t border-line pt-2"]}
      data-state={@w.state}
    >
      <%= if @w.state in [:inactive, :error] or (is_nil(@w.used) and @w.state != :blocked) do %>
        <p>{@label} · {if @w.state == :inactive, do: state(@w), else: "Unavailable"}</p>
      <% else %>
        <div
          class="flex flex-wrap items-baseline justify-between gap-x-1 text-caption"
          data-level={Pace.level(@w)}
        >
          <span class={[
            "wrap-anywhere font-semibold",
            if(Pace.tone(@w) == :stuck, do: "text-stuck-ink", else: "text-ink")
          ]}>
            {@label} {@used}%{if @status, do: " · " <> @status}
          </span>
          <span :if={@w.ends_at} class="ml-auto">{Ontic.Stamp.deadline(@w.ends_at, @now)}</span>
        </div>
        <.meter
          id={@id}
          label={@label <> " used"}
          value={@used}
          mark={@w.elapsed}
          tone={Pace.tone(@w)}
        />
      <% end %>
    </div>
    """
  end

  defp state(%{state: :inactive}), do: Ontic.Agents.Presence.word(:idle)
  defp state(%{state: :error}), do: "Unavailable"
  defp state(w), do: Pace.status_words(w) || "Room"

  def key(p), do: "#{p.harness}-" <> Base.url_encode64(p.profile, padding: false)
  defp name(p), do: harness_text(p.harness) <> " · " <> p.profile

  attr :profiles, :list, required: true
  attr :placement, :atom, values: [:thread, :link, :linked, :more], default: :thread

  attr :active, :any, default: nil

  def rings(assigns) do
    assigns =
      assigns
      |> assign(:active, Logins.pair(assigns.active))
      |> assign(:parted, parted(assigns.profiles, Logins.pair(assigns.active)))

    # The open thread's login stands first, over a hairline. The others keep their order.
    ~H"""
    <%= for p <- @parted do %>
      <span :if={p == :line} class="h-px w-6 bg-line" aria-hidden="true"></span>
      <.ring_button :if={p != :line} p={p} placement={@placement} active={@active} />
    <% end %>
    """
  end

  defp parted(profiles, active) do
    case Enum.split_with(profiles, &(Logins.pair(&1) == active)) do
      {[_ | _] = own, [_ | _] = others} -> own ++ [:line | others]
      {own, others} -> own ++ others
    end
  end

  defp ring_button(assigns) do
    ~H"""
    <.button
      id={if @placement == :more, do: "more-ring-" <> key(@p), else: "toolbar-ring-" <> key(@p)}
      intent={:tertiary}
      class={[current_bar(:row), "size-(--o-hit) shrink-0 p-0!"]}
      aria-current={@active == Logins.pair(@p) && "true"}
      {ring_action(@placement, @p)}
      title={summary(@p)}
      aria-label={summary(@p)}
    >
      <.ring profile={@p} />
    </.button>
    """
  end

  defp ring_action(:thread, p),
    do: %{"phx-click" => "inspect_tab", "phx-value-tab" => "usage", "phx-value-profile" => key(p)}

  defp ring_action(:more, p),
    do: %{navigate: usage_path(key(p)), "phx-click": close_sheet("more-sheet")}

  defp ring_action(:link, p), do: %{navigate: usage_path(key(p))}

  # A linked machine's login outside its threads. Usage and this machine's threads hold
  # this machine's logins alone, so the ring opens that machine.
  defp ring_action(:linked, p),
    do: %{navigate: OnticWeb.InstancesComponents.tab_path("machines", p.machine)}

  defp usage_path(key), do: ~p"/usage?profile=#{key}"

  def ring_profiles(profiles),
    do: Enum.filter(profiles, &(is_nil(&1[:error]) and slots(&1) != []))

  attr :profiles, :list, required: true
  attr :runs, :map, required: true

  attr :label, :string,
    default: nil,
    doc: "words after the ring, which make it a full-width row, as in thread More"

  attr :sheet, :string,
    default: nil,
    doc: "the sheet the ring sits in, which closes before the Inspector opens"

  attr :pre, :string, default: "", doc: "leads the ids when the page draws the ring twice"

  def smart_ring(assigns) do
    assigns = assign(assigns, :profiles, ring_profiles(assigns.profiles))

    ~H"""
    <.phone_ring
      :if={@profiles != []}
      pre={@pre}
      profiles={@profiles}
      runs={@runs}
      label={@label}
      sheet={@sheet}
    />
    """
  end

  defp phone_ring(%{profiles: profiles, runs: runs} = assigns) do
    own =
      Enum.find(
        profiles,
        &(&1.harness == runs[:harness] and
            Ontic.Runtime.Profiles.same_login?(&1.harness, &1.profile, runs[:profile]))
      )

    ranked =
      for p <- profiles, {w, _} <- slots(p), w.state != :inactive, do: Map.put(w, :owner, p)

    ranked = Pace.closest_first(ranked)
    shown = own || List.first(ranked, %{owner: hd(profiles)}).owner
    alert = Enum.any?(ranked, &(&1.owner != shown and Pace.level(&1) in [:near, :used_up]))

    summary =
      summary(shown) <> if(alert, do: ", another profile near or at its limit", else: "")

    assigns =
      assign(assigns,
        shown: shown,
        alert: alert,
        summary: if(assigns.label, do: assigns.label <> ": " <> summary, else: summary),
        click:
          JS.push(if(assigns.sheet, do: close_sheet(assigns.sheet), else: %JS{}), "inspect_tab")
      )

    ~H"""
    <div id={@pre <> "usage-rings"} class="shrink-0 desk:hidden">
      <.button
        id={@pre <> "usage-ring-" <> key(@shown)}
        intent={:tertiary}
        class={
          if @label,
            do: "relative w-full justify-start! gap-2 pl-0!",
            else: "relative size-(--o-hit) p-0!"
        }
        phx-click={@click}
        phx-value-tab="usage"
        phx-value-profile={key(@shown)}
        aria-label={@summary}
        title={@summary}
      >
        <.ring profile={@shown} />
        <span :if={@label}>{@label}</span>
        <span
          :if={@alert}
          id={@pre <> "usage-alert"}
          aria-hidden="true"
          class={[
            "absolute top-0 size-2 rounded-full bg-turn-ink",
            if(@label, do: "left-9", else: "right-0")
          ]}
        />
      </.button>
    </div>
    """
  end

  defp summary(p) do
    windows =
      for {w, _} <- slots(p) do
        used =
          if is_number(w.used) and w.state != :inactive,
            do: "#{Pace.percent(w)}% used · ",
            else: ""

        "#{w.window} #{used}#{state(w)}"
      end

    where = if p[:machine], do: ["on #{p.machine}"], else: []
    where = where ++ elsewhere(p)
    Enum.join([name(p)] ++ List.wrap(p[:account]) ++ where ++ windows, ", ")
  end

  # The other machines the account is signed in on.
  defp elsewhere(p) do
    here = p[:machine] || Ontic.Instances.name()

    case for(%{machine: name} <- p[:signed_in] || [], name != here, uniq: true, do: name) do
      [] -> []
      names -> ["also signed in on " <> Enum.join(names, " and ")]
    end
  end

  # The two rings' radii. With them the outer label, the inner label and the mark stack at
  # noon with at least 1.5 px between them, and the mark clears the inner track.
  @outer 41
  @inner 28

  defp slots(p) do
    windows =
      p.windows
      |> Enum.filter(&(Map.get(&1, :limit, "default") in [nil, "default"]))
      |> Enum.reject(&(&1.state == :error or (&1.state == :ok and is_nil(&1.used))))
      |> Pace.closest_first()

    for {names, radius} <- [{["7d", "30d"], @outer}, {["5h"], @inner}],
        w = Enum.find(windows, &(&1.window in names)),
        do: {w, radius}
  end

  defp ring(assigns) do
    ~H"""
    <span class="relative grid size-11 shrink-0 place-items-center" aria-hidden="true">
      <svg viewBox="-5 -5 110 110" fill="none" class="absolute inset-0 size-full">
        <.track :for={{w, r} <- slots(@profile)} w={w} r={r} />
      </svg>
      <.harness_mark harness={@profile.harness} class="size-2.5 translate-y-0.75" />
    </span>
    """
  end

  defp track(%{w: w, r: r} = assigns) do
    level = if w.state == :inactive, do: :idle, else: Pace.level(w) || :room
    # The inner tick stops at its track's inside edge, which leaves the mark its room.
    {gap, baseline, tick_length} = if r == @inner, do: {64, 41, 9}, else: {44, 19.5, 12}
    sweep = 360 - 2 * gap
    used = if level == :used_up, do: 100, else: clamp(w.used)
    stop = gap + sweep * used / 100
    tick = if level != :idle && is_number(w.elapsed), do: gap + sweep * clamp(w.elapsed) / 100

    assigns =
      assign(assigns,
        level: level,
        gap: gap,
        baseline: baseline,
        stop: stop,
        tick: tick,
        tick_length: tick_length
      )

    ~H"""
    <g data-window={@w.window} data-level={@level} stroke="currentColor" class="text-edge">
      <path
        d={arc(@r, @gap, 360 - @gap)}
        stroke-width="3"
        stroke-dasharray={@level == :idle && "1 7"}
        stroke-linecap="round"
      />
      <path
        :if={@level != :idle && @stop > @gap}
        class={if @level == :used_up, do: "text-stuck-ink", else: "text-graphite"}
        d={arc(@r, @gap, @stop)}
        stroke-width="6"
        stroke-dasharray={@level == :ahead && "8 4"}
      />
      <path
        :if={@level == :near}
        class="text-graphite"
        fill="currentColor"
        d={teeth(@r, @gap, @stop)}
      />
      <g :if={@tick} transform={"rotate(#{@tick} 50 50)"}>
        <path
          :for={{color, width} <- [{"text-canvas", 7}, {"text-ink", 3}]}
          class={color}
          d={"M50 #{50 - @r - 6}v#{@tick_length}"}
          stroke-width={width}
        />
      </g>
      <text
        x="50"
        y={@baseline}
        text-anchor="middle"
        fill="currentColor"
        stroke="none"
        class="text-ink"
        font-size="23"
        font-weight="bold"
      >
        {@w.window}
      </text>
    </g>
    """
  end

  defp clamp(n), do: min(100, max(0, n || 0))

  defp point(r, degrees) do
    a = degrees * :math.pi() / 180
    "#{Float.round(50 + r * :math.sin(a), 2)} #{Float.round(50 - r * :math.cos(a), 2)}"
  end

  defp arc(r, a, b),
    do: "M#{point(r, a)} A#{r} #{r} 0 #{if b - a > 180, do: 1, else: 0} 1 #{point(r, b)}"

  # The inner teeth end where the outer tick starts.
  defp teeth(r, a, b) do
    tip = if r == @inner, do: r + 7, else: r + 8

    for angle <- (a + 6)..(trunc(b) - 6)//14, into: "" do
      "M#{point(r + 2, angle - 5)} L#{point(tip, angle)} L#{point(r + 2, angle + 5)}Z"
    end
  end
end
