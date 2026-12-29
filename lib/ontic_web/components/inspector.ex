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

  attr :profiles, :list, required: true

  attr :active, :any,
    default: nil,
    doc: "the login the open thread runs on, as {harness, profile}: it leads the list"

  attr :pin, :string, default: nil, doc: "the scope picked, or nil where there is none to pick"
  attr :selected, :string, default: nil
  attr :reveal, :integer, default: 0

  attr :now, :any, required: true

  @scopes [{"auto", "Follow thread"}, {"personal", "Personal"}, {"work", "Work"}, {"all", "All"}]

  @doc """
  The Usage tab: the thread's own login first and large, then the others in short rows. The
  scope stands in the others' heading, so no second row of tabs lies under Inspector's. Who
  is signed in, and where, opens from a login's More.
  """
  def usage(assigns) do
    active = assigns.active && Logins.pair(assigns.active)
    {own, others} = Enum.split_with(assigns.profiles, &(Logins.pair(&1) == active))
    assigns = assign(assigns, own: own, others: others, scopes: @scopes)

    ~H"""
    <div data-reveal-scope class="grid min-w-0 content-start gap-5 overflow-y-auto px-3 pb-safe-sheet">
      <section :if={@own != []} aria-labelledby="usage-own-title" class="grid min-w-0 gap-1">
        <h3 id="usage-own-title" class="px-2 text-meta font-semibold text-graphite">This thread</h3>
        <.login
          :for={profile <- @own}
          profile={profile}
          selected={@selected}
          reveal={@reveal}
          now={@now}
          own
        />
      </section>
      <section aria-labelledby="usage-others-title" class="grid min-w-0 gap-1">
        <div
          :if={@pin || @others != []}
          class="flex min-h-(--o-control-sm) items-center justify-between gap-2 px-2"
        >
          <h3 id="usage-others-title" class="text-meta font-semibold text-graphite">
            {if @own == [], do: "Logins", else: "Other logins"}
          </h3>
          <.menu :if={@pin} id="usage-domain" label="Usage domain" class="shrink-0">
            <:trigger
              label={"Usage domain: " <> scope(@pin)}
              class="inline-flex min-h-(--o-control-sm) items-center gap-1 rounded-md px-2 text-meta font-semibold text-ink-2 enabled:hover:bg-hover max-desk:min-h-(--o-hit)"
              chevron="hero-chevron-down-micro"
            >
              {scope(@pin)}
            </:trigger>
            <:item
              :for={{value, label} <- @scopes}
              id={"usage-domain-" <> value}
              checked={value == @pin}
              on_pick={JS.push("usage_domain", value: %{pin: value})}
            >
              {label}
            </:item>
          </.menu>
        </div>
        <.empty_state :if={@profiles == []} id="usage-empty" icon="hero-chart-pie">
          No limits reported for this domain.
        </.empty_state>
        <p :if={@others == [] and @own != [] and @pin} class="px-2 text-meta text-graphite">
          None in this domain.
        </p>
        <div class="grid min-w-0 divide-y divide-line">
          <.login
            :for={profile <- @others}
            profile={profile}
            selected={@selected}
            reveal={@reveal}
            now={@now}
          />
        </div>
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

  defp scope(pin), do: @scopes |> List.keyfind(pin, 0, hd(@scopes)) |> elem(1)

  attr :profile, :map, required: true
  attr :selected, :string, default: nil
  attr :reveal, :integer, default: 0
  attr :now, :any, required: true
  attr :own, :boolean, default: false, doc: "the thread's own login, one limit to a line"

  defp login(%{profile: profile} = assigns) do
    credits = Enum.map(Ontic.Usage.credits(profile), &credit/1)

    assigns =
      assign(assigns,
        key: key(profile),
        limits: Ontic.Usage.visible_limits(profile),
        credits: credit_line(credits),
        details:
          Enum.reject(
            [profile[:account], signed_in(profile) | Enum.map(credits, & &1.why)],
            &is_nil/1
          )
      )

    ~H"""
    <section
      id={"profile-" <> @key}
      aria-current={@key == @selected && "true"}
      class={[current_bar(:row), "grid min-w-0 gap-2 px-2 py-3 text-meta text-graphite"]}
    >
      <.reveal
        :if={@key == @selected}
        id="usage-reveal"
        target={"profile-" <> @key}
        key={"#{@selected}-#{@reveal}"}
      />
      <div class="flex min-w-0 items-center gap-2">
        <h4 class="flex min-w-0 items-center gap-2 text-body font-semibold text-ink">
          <.harness_mark harness={@profile.harness} class="size-4" />
          <span class="min-w-0 truncate" title={name(@profile)}>{name(@profile)}</span>
        </h4>
        <.domain_tag
          :if={@profile.domain}
          domain={@profile.domain}
          class="ml-auto shrink-0 text-caption"
        />
        <.disclosure_button
          :if={@details != []}
          id={"usage-details-button-" <> @key}
          controls={"usage-details-" <> @key}
          class={["shrink-0 px-1!", !@profile.domain && "ml-auto"]}
        >
          <.icon name="hero-ellipsis-horizontal" class="size-4" />
          <span class="sr-only">Details of {name(@profile)}</span>
        </.disclosure_button>
      </div>
      <div
        :if={@details != []}
        id={"usage-details-" <> @key}
        class="hidden rounded-md bg-well px-2.5 py-2 text-caption text-ink-2"
      >
        <p :for={detail <- @details} class="wrap-anywhere">{detail}</p>
      </div>
      <p :if={@profile.error}>Unavailable</p>
      <p :if={is_nil(@profile.error) and @limits == [] and is_nil(@credits)}>
        {Ontic.Agents.Presence.word(:idle)}
      </p>
      <div
        :if={@limits != []}
        class={["grid min-w-0 gap-x-4 gap-y-3", !@own && length(@limits) > 1 && "grid-cols-2"]}
      >
        <.usage_window
          :for={{w, i} <- Enum.with_index(@limits)}
          id={"usage-#{@key}-#{i}"}
          w={w}
          now={@now}
          own={@own}
        />
      </div>
      <p :if={@credits} class="wrap-anywhere text-caption tabular-nums">{@credits}</p>
    </section>
    """
  end

  # One line for all of a login's credits: an empty balance reads "No extra credits", an
  # amount always shows, and any other reason stands in the details.
  defp credit_line([]), do: nil

  defp credit_line(credits) do
    head =
      cond do
        Enum.any?(credits, & &1.empty?) -> "No extra credits"
        Enum.any?(credits, & &1.blocked?) -> "Extra credits · Blocked"
        true -> "Extra credits"
      end

    Enum.join([head | credits |> Enum.map(& &1.money) |> Enum.reject(&is_nil/1)], " · ")
  end

  defp credit(%{detail: detail, state: state}) do
    money? = detail =~ ~r/\d/
    empty? = not money? and detail =~ ~r/empty|no credit/i

    %{
      empty?: empty?,
      blocked?: state == :blocked,
      money: if(money?, do: detail),
      why: if(not money? and not empty? and detail != "", do: "Extra credits: " <> detail)
    }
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
      class={[
        "grid min-w-0 content-start gap-1.5 text-caption tabular-nums",
        !@own && @w.limit != "default" && "col-span-full"
      ]}
      data-state={@w.state}
    >
      <%= if @w.state in [:inactive, :error] or (is_nil(@w.used) and @w.state != :blocked) do %>
        <p>{@label} · {if @w.state == :inactive, do: state(@w), else: "Unavailable"}</p>
      <% else %>
        <div
          class="flex flex-wrap items-baseline justify-between gap-x-1"
          data-level={Pace.level(@w)}
        >
          <span class={[
            "wrap-anywhere font-semibold",
            if(Pace.tone(@w) == :stuck, do: "text-stuck-ink", else: "text-ink")
          ]}>
            {@label} {@used}%{if @own && @status, do: " · " <> @status}
          </span>
          <span
            :if={!@own && @status}
            class={[
              "font-semibold",
              if(Pace.tone(@w) == :stuck, do: "text-stuck-ink", else: "text-ink")
            ]}
          >
            {@status}
          </span>
          <span :if={@own && @w.ends_at} class="ml-auto">
            {Ontic.Stamp.deadline(@w.ends_at, @now)}
          </span>
        </div>
        <.meter
          id={@id}
          label={@label <> " used"}
          value={@used}
          mark={@w.elapsed}
          tone={Pace.tone(@w)}
          size={if @own, do: :md, else: :sm}
        />
        <span :if={!@own && @w.ends_at}>{Ontic.Stamp.deadline(@w.ends_at, @now)}</span>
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

  # The two rings' radii: the week or the month outside, 5 hours inside.
  @outer 43
  @inner 30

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

  # Two calm rings around the program's mark, each filled from noon. Only a window that
  # wants a look adds a sign, and the tooltip says each one in words.
  defp ring(assigns) do
    ~H"""
    <span class="relative grid size-11 shrink-0 place-items-center" aria-hidden="true">
      <svg
        viewBox="-11 -11 122 122"
        fill="none"
        stroke="currentColor"
        stroke-width="7"
        stroke-linecap="round"
        class="absolute inset-0 size-full"
      >
        <.track :for={{w, r} <- slots(@profile)} w={w} r={r} />
      </svg>
      <.harness_mark harness={@profile.harness} class="size-3" />
    </span>
    """
  end

  # Near its limit an arc is ink and ends in a dot. Ahead of pace it is ink with one gap,
  # where the clock stands. Used up it is a full ring in stuck-ink.
  defp track(%{w: w} = assigns) do
    level = if w.state == :inactive, do: :idle, else: Pace.level(w) || :room
    used = if level == :used_up, do: 100, else: clamp(w.used)

    assigns =
      assign(assigns,
        level: level,
        stop: if(level != :idle, do: 3.6 * used, else: 0),
        clock: if(level == :ahead, do: 3.6 * clamp(w.elapsed))
      )

    ~H"""
    <g data-window={@w.window} data-level={@level}>
      <circle
        cx="50"
        cy="50"
        r={@r}
        class="text-line-strong"
        stroke-width={@level == :idle && "3"}
        stroke-dasharray={@level == :idle && "0.1 9"}
      />
      <circle :if={@stop >= 360} cx="50" cy="50" r={@r} class={arc_color(@level)} />
      <path
        :for={{from, to} <- pieces(@r, @stop, @clock)}
        class={arc_color(@level)}
        d={arc(@r, from, to)}
      />
      <circle
        :if={@level == :near}
        cx={x(@r, @stop)}
        cy={y(@r, @stop)}
        r="8.5"
        stroke="none"
        fill="currentColor"
        class="text-ink"
      />
    </g>
    """
  end

  # The arc from noon, in two pieces around the clock when it runs ahead.
  defp pieces(_r, stop, _clock) when stop <= 0 or stop >= 360, do: []
  defp pieces(_r, stop, nil), do: [{0, stop}]

  defp pieces(r, stop, clock) do
    gap = 360 / r
    for {from, to} <- [{0, clock - gap}, {clock + gap, stop}], to > from, do: {from, to}
  end

  defp arc_color(:used_up), do: "text-stuck-ink"
  defp arc_color(:room), do: "text-graphite"
  defp arc_color(_near_or_ahead), do: "text-ink"

  defp clamp(n), do: min(100, max(0, n || 0))

  defp x(r, degrees), do: Float.round(50 + r * :math.sin(degrees * :math.pi() / 180), 2)
  defp y(r, degrees), do: Float.round(50 - r * :math.cos(degrees * :math.pi() / 180), 2)

  defp arc(r, a, b),
    do:
      "M#{x(r, a)} #{y(r, a)} A#{r} #{r} 0 #{if b - a > 180, do: 1, else: 0} 1 #{x(r, b)} #{y(r, b)}"
end
