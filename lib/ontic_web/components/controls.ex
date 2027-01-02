defmodule OnticWeb.Components.Controls do
  @moduledoc """
  Shared controls, imported into every LiveView and component through
  `OnticWeb`'s html_helpers. Each one shows its state at a glance in both
  themes and draws only on look tokens, so it stays readable under any look
  (ontic.web.shell.req.switch_states). `failure/1` and `diagnose/1` draw
  every failure state (ontic.web.shell.req.failure_states).
  `icon_button/1` and `spinner/1` are the icon-only control and the
  loading mark (ontic.web.shell.req.core_controls); `segmented/1` and
  `current_bar/1` draw one choice among a few and the current or
  selected row (ontic.web.shell.req.current_state); `radio_card/1` draws
  one choice among cards with detail, or pick any (ontic.web.threads.req.question_card); `meter/1` draws how
  much of a quota is used (ontic.web.shell.req.usage_page); `empty_state/1`
  draws an empty list (ontic.web.shell.req.empty_states); `picker/1`,
  `filter_bar/1` and `time_field/1` stand where a page would use the
  browser's own select and time controls.

  The switch, the icon button and each segmented option carry
  `data-control`, as `<.button>` carries `data-intent`: while the socket is
  down app.css dims each one that sends an event and lets it take no tap
  (ontic.web.threads.req.honest_connection).
  """
  use Phoenix.Component

  import OnticWeb.CoreComponents,
    only: [button: 1, field_error: 1, icon: 1, input: 1, translate_error: 1]

  alias OnticWeb.Components.Surfaces
  alias OnticWeb.ShellComponents
  alias OnticWeb.Shortcuts
  alias Phoenix.LiveView.JS

  import OnticWeb.Components.Marks,
    only: [agent_mark: 1, harness_color: 1, harness_mark: 1, who: 1]

  @doc """
  A switch: a button with role switch and aria-checked, named for screen
  readers by `label`. Other attributes, such as phx-click, go on the
  button.

    * On: a filled switch-on track with the knob at the right, carrying a
      check.
    * Off: a switch-edge outline with a smaller switch-edge knob at the
      left, so the surface shows through.
    * Disabled: either state at half strength with a lock on the knob. The
      button is disabled, so it takes no click and reads as unavailable.

  The button is a hit target tall (--o-hit), and keyboard focus rings the
  track. The seed keeps the on track, the outline and each knob at 3:1 or
  more against what sits behind them (ontic.web.shell.req.switch_contrast).
  """
  attr :id, :string, required: true
  attr :on, :boolean, required: true
  attr :label, :string, required: true
  attr :disabled, :boolean, default: false
  attr :rest, :global

  def switch(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      role="switch"
      aria-checked={to_string(@on)}
      aria-label={@label}
      disabled={@disabled}
      data-control
      class="group inline-flex h-(--o-hit) shrink-0 cursor-pointer items-center outline-none disabled:cursor-not-allowed"
      {@rest}
    >
      <span
        data-switch-track
        class={[
          "flex h-7 w-12 items-center rounded-full border-2 transition-colors duration-(--o-dur-quick)",
          "group-focus-visible:outline-2 group-focus-visible:outline-offset-2 group-focus-visible:outline-solid group-focus-visible:outline-focus",
          if(@on, do: "border-switch-on bg-switch-on", else: "border-switch-edge"),
          if(@disabled, do: "opacity-50", else: !@on && "group-hover:bg-hover")
        ]}
      >
        <span
          data-switch-knob
          aria-hidden="true"
          class={[
            "grid place-items-center rounded-full transition-all duration-(--o-dur-quick) ease-out",
            knob(@on, @disabled)
          ]}
        >
          <.icon
            :if={@disabled}
            name="hero-lock-closed-micro"
            class={["size-3", if(@on, do: "text-switch-on", else: "text-canvas")]}
          />
          <.icon :if={@on and not @disabled} name="hero-check-micro" class="size-3 text-switch-on" />
        </span>
      </span>
    </button>
    """
  end

  @doc """
  A failure state (ontic.web.shell.req.failure_states): what failed in
  stuck-ink behind an icon, so it never rests on color alone, then the
  page's Retry when it has one, and Ask Operator. The inner block is the
  message; `:title` names the thing that failed above it, for a row.

  `failure` is what Ask Operator sends the Operator: `:what`,
  `:error`, `:at`, `:records` and `:modules` (`Ontic.Diagnose`).
  A failure object that draws its own message and Retry puts `diagnose/1`
  beside them instead. With `linked`, another machine did not answer: nothing
  here broke, so it carries no red and no Ask Operator. With `there`, it broke on that
  linked machine (`diagnose/1`).
  """
  attr :id, :string, required: true
  attr :failure, :map, required: true
  attr :linked, :boolean, default: false
  attr :there, :string, default: nil
  attr :class, :any, default: nil
  slot :inner_block, required: true
  slot :title
  slot :retry

  def failure(assigns) do
    ~H"""
    <div
      id={@id}
      data-failure
      class={["flex flex-wrap items-center gap-x-3 gap-y-2", @class]}
    >
      <div class="grid min-w-0 grow basis-56 gap-0.5">
        <b
          :if={@title != []}
          id={@id <> "-title"}
          class="text-body-sm font-semibold break-words text-ink"
        >
          {render_slot(@title)}
        </b>
        <p
          id={@id <> "-message"}
          role="alert"
          class={[
            "flex items-start gap-1.5 text-body-sm",
            if(@linked, do: "text-graphite", else: "text-stuck-ink")
          ]}
        >
          <.icon :if={!@linked} name="hero-exclamation-circle-mini" class="mt-0.5 size-4 shrink-0" />
          <span class="min-w-0 wrap-anywhere">{render_slot(@inner_block)}</span>
        </p>
      </div>
      <div class="flex shrink-0 flex-wrap items-center gap-2">
        {render_slot(@retry)}
        <.diagnose
          :if={!@linked}
          id={@id <> "-diagnose"}
          failure={@failure}
          there={@there}
          intent={if(@retry == [], do: :secondary, else: :tertiary)}
        />
      </div>
    </div>
    """
  end

  @doc """
  Ask Operator: sends the Operator to find the cause of `failure` and
  opens its thread with the agent already working
  (ontic.web.shell.req.diagnose_thread). The button carries the failure
  signed, so the page that drew it is the only author of what the agent
  reads; `OnticWeb.Live.Diagnose` takes the click on any page. What failed
  on the linked machine `there` goes to the Operator of that machine, and
  one that takes no failure from here gets no button.
  """
  attr :id, :string, required: true
  attr :failure, :map, required: true
  attr :there, :string, default: nil
  attr :intent, :atom, default: :secondary, doc: ":tertiary beside a Retry, which leads"
  attr :class, :any, default: nil

  def diagnose(assigns) do
    %{failure: failure, there: there} = assigns
    failure = if there, do: Map.put(failure, :there, there), else: failure

    assigns = assign(assigns, :token, OnticWeb.Live.Diagnose.sign(failure))
    asked? = there == nil or Ontic.Operator.asked_from_here?(there)
    assigns = assign(assigns, :asked?, asked?)

    ~H"""
    <.button
      :if={@asked?}
      id={@id}
      type="button"
      size="sm"
      intent={@intent}
      phx-click="diagnose"
      phx-value-failure={@token}
      class={@class}
    >
      <.icon name="hero-magnifying-glass-mini" class="size-4" /> Ask Operator
    </.button>
    """
  end

  @doc """
  An empty list (ontic.web.shell.req.empty_states): an icon, one sentence
  that says what comes next, and an optional action, centered in the
  space the list would take, with no box, so every empty list in Ontic
  reads the same and none draws a dashed frame. The inner block is the
  sentence; `:action` holds a `<.button>` or a link.
  """
  attr :id, :string, required: true
  attr :icon, :string, required: true
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true
  slot :action

  def empty_state(assigns) do
    ~H"""
    <div
      id={@id}
      data-empty
      class={["grid justify-items-center gap-3 px-4 py-10 text-center", @class]}
      {@rest}
    >
      <.icon name={@icon} class="size-6 text-icon" />
      <p id={@id <> "-text"} class="max-w-md text-body-sm text-ink-2 text-pretty">
        {render_slot(@inner_block)}
      </p>
      <div :if={@action != []} class="flex flex-wrap justify-center gap-2">
        {render_slot(@action)}
      </div>
    </div>
    """
  end

  @doc "A command or a path on one line in mono, with Copy at its end."
  attr :id, :string, required: true
  attr :text, :string, required: true

  def copy_line(assigns) do
    ~H"""
    <div class="flex items-center gap-2 rounded-md bg-well py-1 pr-1 pl-3">
      <code id={@id} class="min-w-0 flex-1 font-mono text-meta wrap-anywhere text-ink">{@text}</code>
      <.button
        id={@id <> "-copy"}
        type="button"
        intent={:tertiary}
        size="xs"
        data-copy={@text}
        aria-label={"Copy " <> @text}
        class="shrink-0"
      >
        <.icon name="hero-document-duplicate-micro" class="size-3.5" />
        <span data-copy-label>Copy</span>
      </.button>
    </div>
    """
  end

  @doc """
  An icon-only control. `label` is required and becomes its aria-label,
  so a screen reader names it; the icon is aria-hidden.

  It is drawn at `size` (`"md"`, the control height; `"sm"`; `"xs"`
  inside a chip or a toast row) and is the 44 px hit target on the phone:
  md and sm grow to it, and xs keeps its drawn size with an invisible
  44 px ring around it. `tone` is `:quiet` (icon color, a hover tint),
  `:primary` (filled ink, as the composer's Send), `:secondary` (a thin
  outline) or `:on_safe` (canvas on a safe-ink toast); `round` draws
  it as a circle. `pressed` true gives it a stronger fill with an ink ring and sets
  aria-pressed; false sets the attribute and leaves it unlit. `expanded`
  sets aria-expanded, and a soft fill follows the attribute, so a menu
  the browser opens lights its trigger with no round trip. Keyboard
  focus rings it, a disabled one dims, and a click LiveView is waiting on
  dims it with a wait cursor (app.css's .phx-click-loading). With `href`,
  `navigate` or `patch` it renders a link.

      <.icon_button icon="hero-x-mark" label="Close" phx-click="close" />
  """
  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :size, :string, default: "md", values: ~w(md sm xs)
  attr :tone, :atom, default: :quiet, values: [:quiet, :primary, :secondary, :on_safe]
  attr :round, :boolean, default: false
  attr :pressed, :boolean, default: nil
  attr :expanded, :boolean, default: nil
  attr :type, :string, default: "button"
  attr :class, :any, default: nil

  attr :rest, :global,
    include: ~w(href navigate patch method target rel download disabled form name value)

  slot :badge

  def icon_button(assigns) do
    assigns =
      assign(assigns,
        classes: [
          "o-icon-button transition-colors duration-(--o-dur-fast)",
          "disabled:cursor-not-allowed disabled:opacity-50",
          icon_button_size(assigns.size),
          if(assigns.round, do: "rounded-round", else: icon_button_radius(assigns.size)),
          icon_button_look(assigns),
          assigns.class
        ],
        icon_class: icon_size(assigns.size)
      )

    if assigns.rest[:href] || assigns.rest[:navigate] || assigns.rest[:patch] do
      ~H"""
      <.link class={@classes} aria-label={@label} {@rest}>
        <.icon name={@icon} class={@icon_class} />
      </.link>
      """
    else
      ~H"""
      <button
        type={@type}
        class={@classes}
        aria-label={@label}
        aria-pressed={@pressed != nil && to_string(@pressed)}
        aria-expanded={@expanded != nil && to_string(@expanded)}
        data-control
        {@rest}
      >
        <.icon name={@icon} class={@icon_class} />
        {render_slot(@badge)}
      </button>
      """
    end
  end

  # Pressed lights from the server. Expanded lights from aria-expanded, so
  # a menu or sheet the browser opens (Surfaces.menu/1) lights its trigger
  # with no round trip.
  defp icon_button_look(%{pressed: true}),
    do: "bg-control-on text-ink ring-1 ring-ink ring-inset"

  # Unpressed, the lit look follows aria-pressed, so a toggle the browser
  # flips lights with no round trip.
  defp icon_button_look(%{pressed: false, tone: :quiet}),
    do:
      "aria-pressed:bg-control-on aria-pressed:text-ink aria-pressed:ring-1 aria-pressed:ring-ink aria-pressed:ring-inset " <>
        "not-aria-pressed:text-icon not-aria-pressed:not-disabled:hover:bg-hover not-aria-pressed:not-disabled:hover:text-ink"

  defp icon_button_look(%{expanded: expanded, tone: :quiet}) when expanded != nil,
    do:
      "aria-expanded:bg-hover aria-expanded:text-ink " <>
        "not-aria-expanded:text-icon not-aria-expanded:not-disabled:hover:bg-hover not-aria-expanded:not-disabled:hover:text-ink"

  defp icon_button_look(%{expanded: true, tone: :secondary}),
    do: "border border-edge bg-hover text-ink"

  defp icon_button_look(%{tone: tone}), do: tone(tone)

  defp icon_button_size("md"), do: "size-(--o-control) max-desk:size-(--o-hit)"
  defp icon_button_size("sm"), do: "size-(--o-control-sm) max-desk:size-(--o-hit)"

  defp icon_button_size("xs"),
    do:
      "size-6 max-desk:after:absolute max-desk:after:top-1/2 max-desk:after:left-1/2 " <>
        "max-desk:after:size-(--o-hit) max-desk:after:-translate-1/2"

  defp icon_button_radius("xs"), do: "rounded-sm"
  defp icon_button_radius(_size), do: "rounded-md"

  defp icon_size("xs"), do: "size-3.5"
  defp icon_size("sm"), do: "size-4"
  defp icon_size("md"), do: "size-5"

  defp tone(:quiet), do: "text-icon not-disabled:hover:bg-hover not-disabled:hover:text-ink"
  defp tone(:primary), do: "bg-ink text-canvas not-disabled:hover:bg-ink-press"

  defp tone(:secondary),
    do:
      "border border-control-edge contrast-more:border-edge text-ink-2 not-disabled:hover:border-edge not-disabled:hover:bg-hover not-disabled:hover:text-ink"

  defp tone(:on_safe),
    do:
      "text-safe-canvas opacity-70 not-disabled:hover:bg-safe-wash not-disabled:hover:opacity-100"

  @doc """
  One choice among 2 to 5 inline options (ontic.web.shell.req.current_state),
  such as the theme or a grade: a well track holding a button per option,
  in a radiogroup named by `label`. The lit option fills ink with canvas
  text and carries aria-checked true and `data-state="lit"`; an option
  with a `tone` (`:right`, `:wrong`) lights in that signal's ink
  instead, so a grade keeps its color. The rest read aria-checked false
  and `data-state="unlit"`, and only they take the hover tint, so a hover
  never looks lit. With `value` nil no option is lit. A `disabled`
  option dims, takes no click (`data-state="disabled"`) and shows its
  `reason` under the track, never in a title.

  An option with a `harness` wears that harness's mark and color, and
  both go canvas when it is lit. Every option is at least 44 px wide on
  the phone, so a short label such as All keeps its hit area. `wrap` lets
  the options flow onto more rows on a narrow screen, for five marked
  options or for every linked machine.

  A tap sends `on_pick` with the option's value as `phx-value-<name>`;
  other attributes, such as phx-target and phx-value-*, go on every
  option. Each option is `<id>-<value>` and carries `data-value`.

  `lit_by={:aria}` lights the option whose aria-checked is true, for a
  choice its `hook` holds in the browser, starting from `value`.

  `lit_by={:theme}` lights the option html's data-theme holds, through
  the theme-* variants in app.css, so the theme switch is right on first
  paint; its `hook` (ThemeSegment) owns the choice and aria-checked in
  the browser, and the group ignores server patches.

      <.segmented
        id="a1"
        label="Grade"
        value={:right}
        name="mark"
        on_pick="acc-mark"
        options={[%{value: :wrong, label: "Wrong", tone: :wrong, icon: "hero-x-mark-mini"}]}
      />
  """
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, default: nil

  attr :options, :list,
    required: true,
    doc:
      "%{value, label}, with icon, title (on hover), harness, tone, live (an agent works there), count (how many wait), failed (how many failed), dot (something waits), disabled, reason"

  attr :name, :string, default: "value"
  attr :on_pick, :any, default: nil

  attr :size, :string,
    default: "md",
    values: ~w(md sm),
    doc: "sm packs the options tighter, for a narrow track"

  attr :lit_by, :atom, default: :value, values: [:value, :theme, :aria]
  attr :wrap, :boolean, default: false, doc: "options flow onto more rows when narrow"
  attr :hook, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global

  def segmented(assigns) do
    lit? = fn opt -> assigns.lit_by in [:value, :aria] and opt.value == assigns.value end
    assigns = assign(assigns, :options, Enum.map(assigns.options, &Map.put(&1, :lit?, lit?.(&1))))

    ~H"""
    <div
      id={@id}
      role="radiogroup"
      aria-label={@label}
      data-optimistic-group={@lit_by == :value && "segmented"}
      phx-hook={@hook}
      phx-update={@hook && "ignore"}
      class={["flex gap-0.5 rounded-md bg-well p-0.5", @wrap && "flex-wrap", @class]}
    >
      <button
        :for={opt <- @options}
        id={"#{@id}-#{opt.value}"}
        type="button"
        role="radio"
        aria-checked={to_string(opt.lit?)}
        aria-label={opt[:tooltip]}
        title={opt[:tooltip] || opt[:title]}
        aria-describedby={opt[:disabled] && opt[:reason] && "#{@id}-#{opt.value}-reason"}
        data-value={opt.value}
        data-tone={opt[:tone]}
        data-state={segment_state(opt.lit?, opt[:disabled])}
        data-control
        disabled={opt[:disabled]}
        phx-click={@on_pick}
        class={[
          "inline-flex h-7.5 min-w-0 flex-auto cursor-pointer items-center justify-center rounded-sm text-meta font-semibold whitespace-nowrap",
          if(@size == "sm", do: "gap-1 px-2.5", else: "gap-1.5 px-2.5"),
          "transition-colors duration-(--o-dur-fast) max-desk:h-(--o-hit) max-desk:min-w-(--o-hit) disabled:cursor-not-allowed disabled:opacity-50",
          cond do
            @lit_by == :aria ->
              "aria-checked:bg-ink aria-checked:text-canvas aria-checked:shadow-xs not-aria-checked:text-ink-2 enabled:not-aria-checked:hover:bg-hover enabled:not-aria-checked:hover:text-ink"

            opt.lit? ->
              segment_lit(opt[:tone])

            true ->
              "text-ink-2 enabled:not-aria-checked:hover:bg-hover enabled:not-aria-checked:hover:text-ink"
          end,
          @lit_by == :theme && theme_lit(opt.value)
        ]}
        {%{:"phx-value-#{@name}" => opt.value}}
        {@rest}
      >
        <.icon :if={opt[:icon]} name={opt.icon} class="size-3.5 shrink-0" />
        <span
          :if={opt[:live]}
          data-live
          class="o-live-dot size-2 shrink-0 rounded-round bg-live shadow-glow-live"
        >
          <span class="sr-only">live</span>
        </span>
        <.harness_mark :if={opt[:harness]} harness={opt.harness} color={not opt.lit?} />
        <span class={["truncate", opt[:harness] && not opt.lit? && harness_color(opt.harness)]}>
          {opt.label}
        </span>
        <OnticWeb.ShellComponents.badge :if={(opt[:count] || 0) > 0} size={:sm}>
          {opt.count}<span class="sr-only"> waiting</span>
        </OnticWeb.ShellComponents.badge>
        <span
          :if={(opt[:failed] || 0) > 0}
          data-failed
          class={["inline-flex shrink-0", !opt.lit? && "text-stuck-ink"]}
        >
          <.icon name="hero-exclamation-triangle-mini" class="size-4" />
          <span class="sr-only">{opt.failed} failed</span>
        </span>
        <span :if={opt[:dot]} data-dot class="size-2 shrink-0 rounded-full bg-turn">
          <span class="sr-only">waiting</span>
        </span>
      </button>
    </div>
    <p
      :for={opt <- @options}
      :if={opt[:disabled] && opt[:reason]}
      id={"#{@id}-#{opt.value}-reason"}
      class="mt-1 text-meta text-graphite"
    >
      {opt.reason}
    </p>
    """
  end

  defp segment_state(true, _disabled), do: "lit"
  defp segment_state(false, true), do: "disabled"
  defp segment_state(false, _disabled), do: "unlit"

  defp segment_lit(:right), do: "bg-live-ink text-canvas shadow-xs"
  defp segment_lit(:wrong), do: "bg-stuck-ink text-canvas shadow-xs"
  defp segment_lit(_tone), do: "bg-ink text-canvas shadow-xs"

  # The theme switch lights from html's data-theme (app.css's theme-*
  # variants), before its hook has set aria-checked.
  defp theme_lit("system"),
    do: "theme-system:bg-ink theme-system:text-canvas theme-system:shadow-xs"

  defp theme_lit("light"), do: "theme-light:bg-ink theme-light:text-canvas theme-light:shadow-xs"
  defp theme_lit("dark"), do: "theme-dark:bg-ink theme-dark:text-canvas theme-dark:shadow-xs"

  @doc """
  One choice among square tiles, where `<.segmented>`'s five do not
  reach (ontic.web.shell.req.domain_switch): a radiogroup of tiles,
  32 px on the desk (`size="desk"`, which grows to the 44 px hit size
  under the desk breakpoint) and 44 px always (`size="phone"`), each a hero `icon` or a 1 or 2 character `mark` in its
  `tint` class. A tile whose `group` differs from the one before it sits
  after a wider gap, so groups read without words. `caption` names the
  current choice after the tiles, or under them where they fill a phone's
  row, so the choice never rests on the lit tile alone.

  At rest a tile is its glyph in its tint; hover is bg-hover; the lit tile
  is an ink fill with the glyph in canvas. A tile with `diamond` wears an
  8 px turn-ink diamond inside its top right corner, ringed in shelf, and its
  `aria_label` says the count; no number is drawn. On the desk the caption
  shares the tiles' row and truncates, so the group never changes height.
  Tiles past the row's end scroll sideways on the desk, with the lit one kept in
  view, and wrap on the phone. The group carries
  one tab stop on the lit tile, and the arrows, Home and End move between
  tiles (the `.TileSwitch` hook); Enter or Space picks, and the page's
  focus ring (app.css's `:focus-visible`) rings the focused tile. A tap sends
  `on_pick` with the tile's value as `phx-value-<name>`. A `disabled`
  tile draws at half strength, takes no tap and says its `reason` under
  the group. A tile with `swatch` (a fill class, as
  `OnticWeb.Components.Marks.space_fill/1`) is a color choice: a circle
  in that fill inside an edge ring, the lit one ringed in ink with a check
  and a disabled one with a lock, so neither rests on color alone. Each tile is
  `<id>-<value>`, with `:` and other characters a DOM id cannot hold made
  dashes.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, default: nil

  attr :options, :list,
    required: true,
    doc:
      "%{value, label, aria_label, tint, group, waiting, diamond, disabled, reason} with icon, mark or swatch"

  attr :name, :string, default: "value"
  attr :on_pick, :any, default: nil
  attr :size, :string, default: "desk", values: ~w(desk phone)
  attr :caption, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global

  def tile_switch(assigns) do
    options =
      [nil | assigns.options]
      |> Enum.zip(assigns.options)
      |> Enum.map(fn {prev, opt} ->
        Map.merge(opt, %{
          lit?: opt.value == assigns.value,
          break?: prev != nil and prev[:group] != opt[:group],
          dom: assigns.id <> "-" <> String.replace(opt.value, ~r/[^a-zA-Z0-9_-]/, "-")
        })
      end)

    assigns = assign(assigns, :options, options)

    ~H"""
    <div
      class={[
        "flex",
        if(@size == "phone",
          do: "flex-wrap items-center gap-x-2.5 gap-y-1.5",
          else: "flex-wrap items-center gap-x-1.5 gap-y-1"
        ),
        @class
      ]}
      {@rest}
    >
      <div
        id={@id}
        role="radiogroup"
        aria-label={@label}
        data-optimistic-group="tiles"
        phx-hook=".TileSwitch"
        class={[
          "flex max-w-full shrink-0",
          if(@size == "phone",
            do: "flex-wrap gap-1.5",
            else: "-m-1 gap-1 overflow-x-auto overscroll-x-contain p-1 scrollbar-hidden"
          )
        ]}
      >
        <button
          :for={opt <- @options}
          id={opt.dom}
          type="button"
          role="radio"
          aria-checked={to_string(opt.lit?)}
          aria-label={opt[:aria_label] || opt.label}
          title={opt.label}
          tabindex={if(opt.lit? or (@value == nil and opt == hd(@options)), do: "0", else: "-1")}
          data-value={opt.value}
          data-state={if(opt.lit?, do: "lit", else: "unlit")}
          data-waiting={opt[:diamond] && opt.waiting}
          data-control
          disabled={opt[:disabled]}
          aria-describedby={opt[:disabled] && opt[:reason] && opt.dom <> "-reason"}
          phx-click={@on_pick}
          class={[
            "relative grid shrink-0 cursor-pointer place-items-center transition-colors duration-(--o-dur-fast)",
            if(opt[:swatch], do: "rounded-full", else: "rounded-lg"),
            if(@size == "phone", do: "size-(--o-hit)", else: "size-8 max-desk:size-(--o-hit)"),
            opt.break? && if(@size == "phone", do: "ml-2", else: "ml-1"),
            cond do
              opt[:swatch] && opt[:disabled] -> "cursor-not-allowed opacity-50"
              opt[:swatch] -> "hover:bg-hover"
              opt.lit? -> "bg-focus text-canvas"
              opt[:disabled] -> [opt[:tint], "cursor-not-allowed opacity-50"]
              true -> [opt[:tint], "hover:bg-hover"]
            end
          ]}
          {%{:"phx-value-#{@name}" => opt.value}}
        >
          <.icon :if={opt[:icon]} name={opt.icon} class="size-4" />
          <span :if={opt[:mark]} class="text-meta leading-flat font-bold">{opt.mark}</span>
          <span
            :if={opt[:swatch]}
            aria-hidden="true"
            data-swatch
            class={[
              "grid place-items-center rounded-full text-canvas inset-ring inset-ring-edge",
              if(@size == "phone", do: "size-7", else: "size-6 max-desk:size-7"),
              opt.swatch,
              opt.lit? && "ring-2 ring-ink ring-offset-2 ring-offset-raised"
            ]}
          >
            <.icon :if={opt.lit?} name="hero-check-micro" class="size-4" />
            <.icon :if={opt[:disabled]} name="hero-lock-closed-micro" class="size-3.5" />
          </span>
          <span
            :if={opt[:diamond]}
            aria-hidden="true"
            class="absolute top-0.5 right-0.5 size-2 rotate-45 rounded-2xs bg-turn-ink ring-2 ring-shelf"
          >
          </span>
        </button>
      </div>
      <p
        :if={@caption}
        id={@id <> "-caption"}
        class={[
          "min-w-0 truncate text-meta text-graphite",
          if(@size == "phone", do: "flex-1 basis-24 px-0.5", else: "flex-1")
        ]}
      >
        {@caption}
      </p>
      <p
        :for={opt <- @options}
        :if={opt[:disabled] && opt[:reason]}
        id={opt.dom <> "-reason"}
        class="basis-full text-meta text-graphite"
      >
        {opt.reason}
      </p>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".TileSwitch">
        // One tab stop for the group, on the lit tile; the arrows, Home and
        // End move between tiles, and Enter or Space picks the focused one. The
        // lit tile scrolls into the strip's view, and the page never moves.
        export default {
          reveal() {
            const lit = this.el.querySelector("[aria-checked=true]")
            const key = lit?.dataset.value
            if (!lit || key === this.lit) return
            this.lit = key
            const strip = this.el.getBoundingClientRect()
            const tile = lit.getBoundingClientRect()
            const gap = tile.width / 2
            if (tile.left < strip.left) this.el.scrollLeft -= strip.left - tile.left + gap
            if (tile.right > strip.right) this.el.scrollLeft += tile.right - strip.right + gap
          },
          updated() { this.reveal() },
          mounted() {
            this.reveal()
            this.el.addEventListener("keydown", event => {
              const tiles = [...this.el.querySelectorAll("[role=radio]:not(:disabled)")]
              const at = tiles.indexOf(document.activeElement)
              if (at < 0) return
              const to = {
                ArrowRight: at + 1, ArrowDown: at + 1, ArrowLeft: at - 1, ArrowUp: at - 1,
                Home: 0, End: tiles.length - 1,
              }[event.key]
              if (to === undefined) return
              event.preventDefault()
              const next = tiles[(to + tiles.length) % tiles.length]
              tiles.forEach(tile => tile.tabIndex = tile === next ? 0 : -1)
              next.focus()
            })
          },
        }
      </script>
    </div>
    """
  end

  @doc """
  One choice among cards with detail: a full-width row with its `label`
  and an optional `description`, drawn on a native radio input, or a
  checkbox when `multiple` (pick any). The row draws its boundary in
  `edge` and is a hit target tall on the phone. Checked, it carries the 2 px
  leading ink bar `current_bar(:row)` draws and an ink check glyph, a
  circle for one choice and a square for pick any, so the choice never
  rests on color; the input's checked state lights both, before the server
  answers. Hover is bg-hover; keyboard focus rings the row. Other
  attributes, such as `phx-click`, go on the input. A choice that has a
  mark, such as a harness and profile pair, passes its marks as the inner
  block in place of `label`. Inside `radio_list/1` it sets `in_list`: the
  list draws the one boundary and the hairlines between rows, and the row
  sits a control tall on the desk.

      <.radio_card id="q-0-red" name="answers[0][pick]" value="Red" label="Red" checked />
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, required: true
  attr :label, :string, default: nil, doc: "the choice's words, unless the inner block draws it"
  attr :description, :string, default: nil
  attr :checked, :boolean, default: false
  attr :multiple, :boolean, default: false, doc: "a checkbox, for a pick-any question"
  attr :disabled, :boolean, default: false

  attr :in_list, :boolean,
    default: false,
    doc: "a row of `radio_list/1`, which draws its boundary"

  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block

  def radio_card(assigns) do
    ~H"""
    <label
      id={@id}
      data-control
      data-state={if(@checked, do: "checked", else: "unchecked")}
      class={[
        "group relative flex min-h-(--o-hit) cursor-pointer items-start gap-2.5 px-3",
        if(@in_list,
          do: "py-2.5 active:bg-hover desk:min-h-(--o-control-sm) desk:py-1.5",
          else: "rounded-md border border-edge py-2.5 hover:bg-hover desk:min-h-(--o-control)"
        ),
        "transition-colors duration-(--o-dur-fast)",
        "has-focus-visible:ring-2 has-focus-visible:ring-focus",
        @in_list && "has-focus-visible:rounded-md has-focus-visible:ring-inset",
        "has-disabled:cursor-not-allowed has-disabled:opacity-50 has-disabled:hover:bg-transparent has-disabled:active:bg-transparent",
        checked_bar(),
        @class
      ]}
    >
      <input
        id={@id <> "-input"}
        type={if(@multiple, do: "checkbox", else: "radio")}
        name={@name}
        value={@value}
        checked={@checked}
        aria-checked={to_string(@checked)}
        disabled={@disabled}
        class="peer sr-only"
        {@rest}
      />
      <span
        aria-hidden="true"
        class={[
          "mt-0.5 grid size-4 shrink-0 place-items-center border border-edge bg-raised text-canvas",
          "peer-checked:border-ink peer-checked:bg-ink peer-checked:*:visible",
          if(@multiple, do: "rounded-xs", else: "rounded-round")
        ]}
      >
        <.icon name="hero-check-micro" class="invisible size-3" />
      </span>
      <span class="grid min-w-0 flex-1 gap-0.5">
        <span :if={@inner_block == []} class="text-body-sm font-semibold text-ink wrap-anywhere">
          {@label}
        </span>
        <span :if={@inner_block != []} class="min-w-0 text-body-sm">{render_slot(@inner_block)}</span>
        <span :if={@description} class="text-meta text-graphite wrap-anywhere">
          {@description}
        </span>
      </span>
    </label>
    """
  end

  @doc """
  A short list of `radio_card/1` rows under one `legend`: one `edge`
  boundary around them all and a `line` hairline between rows, so a sheet
  that lists ten choices draws one box per list, not ten, and fits more of
  them before it scrolls. Pass each row `in_list`.

      <.radio_list id="house-model" legend="Model">
        <.radio_card :for={m <- @models} id={"m-" <> m.id} name="model" value={m.id} label={m.label} in_list />
      </.radio_list>
  """
  attr :id, :string, required: true
  attr :legend, :string, required: true
  attr :rest, :global
  slot :inner_block, required: true

  def radio_list(assigns) do
    ~H"""
    <fieldset id={@id} class="grid min-w-0 grid-cols-1" {@rest}>
      <legend class="mb-1.5 text-meta font-semibold text-graphite">{@legend}</legend>
      <.choice_list id={@id <> "-rows"}>{render_slot(@inner_block)}</.choice_list>
    </fieldset>
    """
  end

  @doc """
  A joined list of choices (ontic.web.shell.req.choice_list), the variant of
  `radio_card/1` for options that answer one question: one `edge` boundary
  around every row and a `line` hairline between them, so a question with
  four options draws one box, not four. Pass each `radio_card/1` `in_list`.

  `:other` makes the last row a field for their own words, "Something else",
  at the rows' height and text edge. Its mark fills ink once the field holds
  text, a circle for one choice and a square when `multiple`, as a picked
  row's does. The field carries `data-other`.

      <.choice_list id="q-0">
        <.radio_card id="q-0-red" name="answers[0][pick]" value="Red" label="Red" in_list />
        <:other id="q-0-other" name="answers[0][other]" label="Your own answer" />
      </.choice_list>
  """
  attr :id, :string, required: true
  attr :multiple, :boolean, default: false, doc: "its rows are pick any"
  attr :rest, :global
  slot :inner_block, required: true

  slot :other, doc: "the last row, a field for an answer the list lacks" do
    attr :id, :string, required: true
    attr :name, :string, required: true
    attr :label, :string, required: true, doc: "names the field for a screen reader"
    attr :placeholder, :string
  end

  def choice_list(assigns) do
    ~H"""
    <div
      id={@id}
      data-choice-list
      class="grid min-w-0 grid-cols-1 divide-y divide-line overflow-hidden rounded-md border border-edge [&:not(:has(>*))]:hidden"
      {@rest}
    >
      {render_slot(@inner_block)}
      <label
        :for={other <- @other}
        id={other.id <> "-row"}
        class={[
          "group relative flex min-h-(--o-hit) cursor-text items-center gap-2.5 px-3 desk:min-h-(--o-control)",
          "transition-colors duration-(--o-dur-fast) hover:bg-hover",
          "has-focus-visible:rounded-md has-focus-visible:ring-2 has-focus-visible:ring-focus has-focus-visible:ring-inset",
          "not-has-placeholder-shown:before:absolute not-has-placeholder-shown:before:inset-y-1 not-has-placeholder-shown:before:left-0",
          "not-has-placeholder-shown:before:w-0.5 not-has-placeholder-shown:before:rounded-full not-has-placeholder-shown:before:bg-ink"
        ]}
      >
        <input
          id={other.id}
          type="text"
          name={other.name}
          value=""
          autocomplete="off"
          data-other
          aria-label={other.label}
          placeholder={other[:placeholder] || "Something else"}
          class="peer min-w-0 flex-1 bg-transparent py-1.5 text-body-sm text-ink outline-none placeholder:text-graphite"
        />
        <span
          aria-hidden="true"
          class={[
            "order-first grid size-4 shrink-0 place-items-center border border-ink bg-ink text-canvas",
            "peer-placeholder-shown:border-edge peer-placeholder-shown:bg-raised peer-placeholder-shown:*:invisible",
            if(@multiple, do: "rounded-xs", else: "rounded-round")
          ]}
        >
          <.icon name="hero-check-micro" class="size-3" />
        </span>
      </label>
    </div>
    """
  end

  @doc """
  One value from a list, in a form (ontic.web.shell.req.picker), where a
  native select would draw the browser's own list: a field-shaped button
  that reads the current choice and opens a `<.menu>` of the options, the
  current one checked, on the desk, and on the phone a fit sheet of 44 px
  buttons under its label with a check on the current one, which the sheet
  focuses and scrolls to (docs/design/STYLE.md, Phone sheets). It sits in a form as a select does. Each option is a
  hidden radio input, a pick checks it, and the form's phx-change and submit
  carry the value under `name`.

  `options` are `{label, value}` pairs, or maps with `:label` and `:value`
  and whatever `:option` reads to draw a mark beside the words; `prompt`
  adds a first option with no value. With a `value` no option holds, the
  first is current, as in a select. `errors` turn the edge stuck and list
  under it, and `dirty` draws the turn-ink leading bar, as `<.input>` does.
  The button is `#<id>-button`, the list `#<id>-menu`, the phone's sheet
  `#<id>-sheet`, and each item carries its value in data-value.

      <.picker field={@form[:kind]} label="Kind" options={[{"Unit", "unit"}, {"Program", "program"}]} />
  """
  attr :id, :string, default: nil
  attr :name, :string, default: nil
  attr :value, :any, default: nil
  attr :field, Phoenix.HTML.FormField, default: nil
  attr :label, :string, required: true
  attr :options, :list, required: true
  attr :prompt, :string, default: nil, doc: "a first option that holds no value"
  attr :errors, :list, default: []
  attr :dirty, :boolean, default: false, doc: "a pick not saved"
  attr :saved, :string, default: nil, doc: "the saved value, which LeaveGuard holds the pick to"
  attr :label_class, :any, default: "mb-1 block text-meta font-semibold text-ink-2"
  attr :class, :any, default: "mb-2"
  slot :option, doc: "draws an option, given its map; its label by default"

  def picker(%{field: %Phoenix.HTML.FormField{} = field} = assigns) do
    errors = if Phoenix.Component.used_input?(field), do: field.errors, else: []

    assigns
    |> assign(
      field: nil,
      id: assigns.id || field.id,
      name: assigns.name || field.name,
      value: if(assigns.value == nil, do: field.value, else: assigns.value),
      errors: Enum.map(errors, &translate_error/1)
    )
    |> picker()
  end

  def picker(assigns) do
    options = options(assigns.options, assigns.prompt)

    assigns =
      assign(assigns, options: options, current: current(options, assigns.value))

    ~H"""
    <div data-picker class={["min-w-0", @class]}>
      <span class={@label_class}>{@label}</span>
      <.option_inputs
        id={@id}
        name={@name}
        options={@options}
        current={@current}
        saved={@saved}
      />
      <Surfaces.menu
        id={@id}
        label={@label}
        phone_open={Surfaces.open_sheet(@id <> "-sheet")}
        phone_target={@id <> "-sheet"}
        class="*:last:right-auto *:last:left-0"
      >
        <:trigger
          label={@label <> ": " <> @current.label}
          chevron="hero-chevron-down-micro"
          class={[
            "flex min-h-(--o-control) w-full min-w-0 items-center gap-2 rounded-md border bg-raised py-2 pr-2 pl-3 text-left text-body-sm text-ink",
            "transition-colors duration-(--o-dur-fast) not-disabled:hover:bg-hover aria-expanded:bg-hover max-desk:min-h-12",
            "disabled:cursor-not-allowed disabled:opacity-50",
            if(@errors != [], do: "border-stuck", else: "border-edge"),
            @dirty && "border-l-3 border-l-turn-ink"
          ]}
        >
          <span
            data-current
            class={[
              "min-w-0 flex-1",
              if(@option == [], do: "truncate", else: "flex items-center gap-2")
            ]}
          >
            <.option_words option={@current} slots={@option} />
          </span>
        </:trigger>
        <:item
          :for={{option, i} <- Enum.with_index(@options)}
          class="wrap-anywhere"
          value={option.value}
          checked={option.value == @current.value}
          on_pick={check(@id, i)}
        >
          <.option_words option={option} slots={@option} />
        </:item>
      </Surfaces.menu>
      <%!-- On the phone the trigger opens a fit sheet of 44 px rows under
           the label, the current one checked, in place of the menu
           (docs/design/STYLE.md, Phone sheets). --%>
      <Surfaces.sheet
        id={@id <> "-sheet"}
        desk={:none}
        trigger={"#" <> @id <> "-button"}
        focus="[aria-current=true]"
        pad={false}
        class="max-desk:max-h-fit-sheet"
        role="dialog"
        aria-labelledby={@id <> "-sheet-title"}
      >
        <div class="flex shrink-0 items-center justify-between gap-2 px-4 pb-1">
          <h2 id={@id <> "-sheet-title"} class="text-body font-semibold text-ink">{@label}</h2>
          <.icon_button
            id={@id <> "-sheet-close"}
            icon="hero-x-mark"
            label={"Close " <> @label}
            phx-click={Surfaces.close_sheet(@id <> "-sheet")}
          />
        </div>
        <div
          role="group"
          aria-label={@label}
          data-choices
          class="grid min-h-0 grid-cols-1 divide-y divide-line overflow-y-auto overscroll-contain px-4 pb-safe-sheet"
        >
          <button
            :for={{option, i} <- Enum.with_index(@options)}
            id={"#{@id}-sheet-#{i}"}
            type="button"
            aria-current={option.value == @current.value && "true"}
            data-value={option.value}
            phx-click={check(@id, i) |> Surfaces.close_sheet(@id <> "-sheet")}
            class="menu-item rounded-none! px-0! wrap-anywhere"
          >
            <span class={["min-w-0 flex-1", @option != [] && "flex items-center gap-2"]}>
              <.option_words option={option} slots={@option} />
            </span>
            <.icon
              :if={option.value == @current.value}
              name="hero-check"
              class="size-5 shrink-0 text-ink"
            />
          </button>
        </div>
      </Surfaces.sheet>
      <.field_error :for={message <- @errors}>{message}</.field_error>
    </div>
    """
  end

  @doc """
  A list's filters in one row (ontic.web.shell.req.filter_bar): their search,
  then a chip per filter. A chip opens a `<.menu>` of its options, the
  current one checked. At its default it reads its label ("Priority"), or
  the label and the default's words where that says what shows ("Status:
  Active", with `show_default`). Set, it fills ink, reads its label and
  value ("Priority: P1") and carries a clear control that puts the default
  back. Clear filters shows while anything is set and runs `clear`.

  On the phone a Filters button opens the same chips as full-width rows
  in a sheet. It fills when filters are set and shows their count in a badge.
  Clear filters also shows beside the closed sheet. With `source` false,
  when the list has nothing to filter, the bar draws nothing.

  It is the form: its phx-change takes every pick and every word of the
  search, under `form`'s names. Each `:filter` names its `field` and its
  `options` as `picker/1` takes them; its inner block draws one option,
  given its map, so a harness or a domain wears its mark. `sort` makes the
  chip an order, which is never counted or filled.

      <.filter_bar id="ticket-filters" form={@form} search="Search tickets" clear={JS.patch("/tickets")} phx-change="filter">
        <:filter field={:status} label="Status" options={[{"Active", ""}, {"Closed", "closed"}]} show_default />
        <:filter field={:sort} label="Sort" options={@sorts} sort />
      </.filter_bar>
  """
  attr :id, :string, required: true
  attr :form, Phoenix.HTML.Form, required: true
  attr :source, :boolean, default: true, doc: "whether the list has anything to filter"
  attr :search, :string, default: nil, doc: "names the search field, the form's :q; nil for none"
  attr :pause, :integer, default: 150, doc: "how many ms the search waits for the next key"
  attr :clear, :any, required: true, doc: "the event or JS Clear filters runs"
  attr :class, :any, default: "mb-4"
  attr :rest, :global

  slot :filter, required: true do
    attr :field, :atom, required: true
    attr :label, :string, required: true
    attr :options, :list, required: true, doc: "the first is the default"
    attr :show_default, :boolean, doc: "reads the default's words at rest"
    attr :sort, :boolean, doc: "an order, not a filter"
  end

  def filter_bar(assigns) do
    chips =
      for filter <- assigns.filter do
        options = options(filter.options, nil)
        field = assigns.form[filter.field]
        current = current(options, field.value)
        default? = current.value == hd(options).value
        sort? = filter[:sort] == true

        %{
          id: "#{assigns.id}-#{filter.field}",
          name: field.name,
          label: filter.label,
          options: options,
          current: current,
          slots: if(filter.inner_block, do: [filter], else: []),
          set?: not default? and not sort?,
          sort?: sort?,
          moved?: not default?,
          words?: not default? or sort? or filter[:show_default] == true
        }
      end

    searched? = assigns.search != nil and assigns.form[:q].value not in [nil, ""]

    assigns =
      assign(assigns,
        chips: chips,
        set: Enum.count(chips, & &1.set?),
        clear?: searched? or Enum.any?(chips, & &1.moved?)
      )

    ~H"""
    <.form
      :if={@source}
      for={@form}
      id={@id}
      data-filter-bar
      class={["flex min-w-0 flex-wrap items-center gap-2", @class]}
      {@rest}
    >
      <div
        :if={@search}
        class={["min-w-0 max-desk:flex-1 desk:w-64", @clear? && "max-desk:min-w-32"]}
      >
        <.input
          bare
          id={@id <> "-q"}
          field={@form[:q]}
          type="search"
          size="sm"
          aria-label={@search}
          placeholder={@search}
          phx-debounce={@pause}
          autocomplete="off"
        />
      </div>
      <.button
        id={@id <> "-open"}
        type="button"
        aria-haspopup="dialog"
        aria-expanded="false"
        aria-controls={@id <> "-sheet"}
        phx-click={Surfaces.open_sheet(@id <> "-sheet")}
        intent={if(@set > 0, do: :primary, else: :secondary)}
        class="desk:hidden"
      >
        <.icon name="hero-adjustments-horizontal-mini" class="size-4" /> Filters
        <ShellComponents.badge :if={@set > 0} id={@id <> "-count"} tone={:quiet}>
          {@set}
        </ShellComponents.badge>
      </.button>
      <.button
        :if={@clear?}
        id={@id <> "-clear-phone"}
        type="button"
        intent={:tertiary}
        size="sm"
        phx-click={@clear}
        class="desk:hidden"
      >
        Clear filters
      </.button>
      <Surfaces.sheet
        id={@id <> "-sheet"}
        desk={:flow}
        trigger={"#" <> @id <> "-open"}
        focus={"#" <> @id <> "-close"}
        detents={[:medium, :large]}
        pad={false}
        aria-label="Filters"
      >
        <div class="flex items-center justify-between gap-2 px-4 pb-2 desk:hidden">
          <h2 class="text-body font-semibold text-ink">Filters</h2>
          <.icon_button
            id={@id <> "-close"}
            icon="hero-x-mark"
            label="Close filters"
            phx-click={Surfaces.close_sheet(@id <> "-sheet")}
          />
        </div>
        <div class="grid min-h-0 flex-1 content-start gap-2 overflow-y-auto overscroll-contain px-4 pb-safe-sheet desk:contents">
          <.filter_chip :for={chip <- @chips} chip={chip} />
          <.button
            :if={@clear?}
            id={@id <> "-clear"}
            type="button"
            intent={:tertiary}
            size="sm"
            phx-click={@clear}
          >
            Clear filters
          </.button>
        </div>
      </Surfaces.sheet>
    </.form>
    """
  end

  attr :chip, :map, required: true

  # The chip's parts share one boundary: the menu's trigger, then the clear
  # control while the filter is set.
  defp filter_chip(assigns) do
    ~H"""
    <div
      id={@chip.id <> "-chip"}
      data-filter-chip
      data-set={@chip.set?}
      data-sort={@chip.sort?}
      class={[
        "flex min-h-(--o-control-sm) min-w-0 items-stretch rounded-md border max-desk:min-h-(--o-hit)",
        if(@chip.set?,
          do:
            "border-ink bg-ink text-canvas transition-colors duration-(--o-dur-fast) hover:bg-ink-press",
          else: "border-control-edge contrast-more:border-edge text-ink-2 hover:text-ink"
        )
      ]}
    >
      <.option_inputs
        id={@chip.id}
        name={@chip.name}
        options={@chip.options}
        current={@chip.current}
      />
      <Surfaces.menu
        id={@chip.id}
        label={@chip.label}
        class="min-w-0 max-desk:flex-1 *:last:right-auto *:last:left-0"
      >
        <:trigger
          label={@chip.label <> ": " <> @chip.current.label}
          chevron="hero-chevron-down-micro"
          class={[
            "flex h-full w-full min-w-0 items-center gap-1 rounded-md pr-1.5 pl-2.5 text-left text-meta",
            "transition-colors duration-(--o-dur-fast)",
            if(@chip.set?,
              do: "rounded-r-none font-semibold *:last:text-canvas!",
              else: "font-medium hover:bg-hover aria-expanded:bg-hover"
            )
          ]}
        >
          <span class="shrink-0">{@chip.label}{if @chip.words?, do: ":"}</span>
          <span :if={@chip.words?} data-current class="max-w-48 min-w-0 truncate">
            {@chip.current.label}
          </span>
        </:trigger>
        <:item
          :for={{option, i} <- Enum.with_index(@chip.options)}
          class="wrap-anywhere"
          value={option.value}
          checked={option.value == @chip.current.value}
          on_pick={check(@chip.id, i)}
        >
          <.option_words option={option} slots={@chip.slots} />
        </:item>
      </Surfaces.menu>
      <button
        :if={@chip.set?}
        id={@chip.id <> "-clear"}
        type="button"
        aria-label={"Clear " <> String.downcase(@chip.label)}
        data-control
        phx-click={check(@chip.id, 0)}
        class="grid w-7 shrink-0 cursor-pointer place-items-center rounded-r-md max-desk:w-(--o-hit)"
      >
        <.icon name="hero-x-mark-micro" class="size-4" />
      </button>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :options, :list, required: true
  attr :current, :map, required: true
  attr :saved, :string, default: nil

  # The values picker/1 and filter_bar/1 send: one radio input per option,
  # out of sight, which a pick clicks, so the browser keeps the choice and
  # the form sends it as it would a select's.
  defp option_inputs(assigns) do
    ~H"""
    <span hidden data-saved={@saved}>
      <input
        :for={{option, i} <- Enum.with_index(@options)}
        id={"#{@id}-option-#{i}"}
        type="radio"
        name={@name}
        value={option.value}
        checked={option.value == @current.value}
      />
    </span>
    """
  end

  attr :option, :map, required: true
  attr :slots, :list, required: true

  # An option's words, or what the caller's slot draws for it. In the list
  # the words are bare text, so a long list stays light.
  defp option_words(assigns) do
    ~H|{if @slots == [], do: @option.label, else: render_slot(@slots, @option)}|
  end

  # A click on the hidden radio input checks it and sends the form's change.
  defp check(id, index), do: JS.dispatch("click", to: "##{id}-option-#{index}")

  defp options(options, prompt) do
    given =
      Enum.map(options, fn
        {label, value} -> %{label: to_string(label), value: to_string(value)}
        %{value: value} = option -> %{option | value: to_string(value)}
        value -> %{label: to_string(value), value: to_string(value)}
      end)

    if prompt, do: [%{label: prompt, value: ""} | given], else: given
  end

  # With no match, or no value, the first option is current, as in a select.
  defp current(options, value) do
    value = to_string(value || "")
    Enum.find(options, hd(options), &(&1.value == value))
  end

  @slots for hour <- 0..23,
             minute <- ["00", "30"],
             clock = String.pad_leading("#{hour}", 2, "0") <> ":" <> minute,
             do: %{
               value: clock,
               label: clock,
               keys: ["#{hour}:#{minute}", String.replace(clock, ":", ""), "#{hour}#{minute}"]
             }

  @doc """
  A wall time they set, shown in the chosen format
  (ontic.web.shell.req.time_field): a field that holds HH:MM, with a
  `<.combobox>` of half-hour slots under it. They pick a slot or type any
  minute. 8, 815 and 0815 all settle on a time (08:00, 08:15) as they leave
  the field, and what reads as no time goes back to the last one. The form
  hears only a whole time, so half a time never reaches the server.

      <.time_field id="alerts-from" name="from" label="From" value="22:00" />
  """
  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, default: nil
  attr :up, :boolean, default: false, doc: "its list opens above the field, near a page's foot"

  def time_field(assigns) do
    twelve? = Ontic.Stamp.preferences().twelve?

    slots =
      if twelve?,
        do:
          Enum.map(@slots, fn slot ->
            text = field_time(slot.value)
            %{slot | label: text, value: text}
          end),
        else: @slots

    assigns = assign(assigns, slots: slots, twelve?: twelve?)

    ~H"""
    <div
      id={@id <> "-field"}
      data-time-field
      data-twelve={@twelve?}
      phx-hook=".TimeField"
      class="relative mb-2 min-w-0"
    >
      <label for={@id} class="mb-1 block text-meta font-semibold text-ink-2">{@label}</label>
      <div class="relative">
        <.input
          bare
          id={@id}
          name={if @twelve?, do: @id <> "-display", else: @name}
          value={field_time(@value)}
          maxlength={if @twelve?, do: "8", else: "5"}
          pattern={
            if @twelve?, do: "(1[0-2]|[1-9]):[0-5][0-9] [AP]M", else: "([01][0-9]|2[0-3]):[0-5][0-9]"
          }
          placeholder={if @twelve?, do: "h:mm AM/PM", else: "HH:MM"}
          autocomplete="off"
          class="pr-9 tabular-nums"
        />
        <.icon
          name={Ontic.Icons.of(:time)}
          class="pointer-events-none absolute top-1/2 right-3 size-4 -translate-y-1/2 text-icon"
        />
      </div>
      <Surfaces.combobox
        id={@id <> "-slots"}
        for={"#" <> @id}
        anchor={"#" <> @id <> "-field"}
        label={@label}
        options={@slots}
        up={@up}
        browse
        empty={"Any minute works, such as #{Ontic.Stamp.wall("08:15")}."}
        class="pointer-events-none absolute inset-0"
      />
      <input :if={@twelve?} type="hidden" name={@name} value={@value} />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".TimeField">
        // Holds the field to HH:MM. Input events of half a time stop here,
        // past the combobox on the field but before LiveView on window, so
        // the form hears only a whole time. Leaving the field, or Enter,
        // settles what they typed and closes the list.
        const WHOLE = /^([01]\d|2[0-3]):[0-5]\d$/
        const settle = text => {
          const m = text.trim().match(/^(\d{1,2})[:. ]?(\d{2})?$/)
          if (!m) return null
          const clock = m[1].padStart(2, "0") + ":" + (m[2] || "00")
          return WHOLE.test(clock) ? clock : null
        }
        export default {
          mounted() {
            this.input = this.el.querySelector("input")
            this.hidden = this.el.querySelector("input[type=hidden]")
            this.whole = () => {
              if (!this.hidden) return WHOLE.test(this.input.value)
              const m = this.input.value.match(/^(1[0-2]|[1-9]):([0-5][0-9]) ([AP])M$/)
              if (!m) return false
              const hour = Number(m[1]) % 12 + (m[3] === "P" ? 12 : 0)
              this.hidden.value = String(hour).padStart(2, "0") + ":" + m[2]
              return true
            }
            this.slots = this.el.querySelector("[data-kind=combobox]")
            this.last = this.input.value
            this.el.addEventListener("input", e => {
              if (this.whole()) this.last = this.input.value
              else e.stopPropagation()
            })
            this.el.addEventListener("change", e => {
              if (this.whole()) return
              e.stopPropagation()
              this.finish()
            })
            this.input.addEventListener("keydown", e => {
              if (e.key !== "Enter" || e.isComposing) return
              const whole = this.whole()
              if (whole && this.slots.dataset.state !== "open") return
              e.preventDefault()
              if (whole) this.shut()
              else this.finish()
            })
            this.input.addEventListener("blur", () => this.shut())
          },
          finish() {
            if (this.hidden) {
              const m = this.input.value.trim().match(/^(1[0-2]|0?[1-9])[:. ]?([0-5]\d)?\s*([ap])m?$/i)
              const clock = settle(this.input.value)
              if (m) this.input.value = Number(m[1]) + ":" + (m[2] || "00") + " " + m[3].toUpperCase() + "M"
              else if (clock) {
                const hour = Number(clock.slice(0, 2))
                this.input.value = (hour % 12 || 12) + clock.slice(2) + (hour < 12 ? " AM" : " PM")
              } else this.input.value = this.last
            } else this.input.value = settle(this.input.value) || this.last
            this.input.dispatchEvent(new Event("input", {bubbles: true}))
            this.shut()
          },
          shut() { this.js().setAttribute(this.slots, "data-state", "closed") },
          updated() { if (document.activeElement !== this.input) this.last = this.input.value },
        }
      </script>
    </div>
    """
  end

  # A field takes a plain space before AM and PM, as they type it.
  defp field_time(value),
    do: value && value |> Ontic.Stamp.wall() |> String.replace("\u00A0", " ")

  # current_bar(:row)'s 2 px ink bar, lit by the card's own checked input.
  defp checked_bar,
    do:
      "has-checked:before:absolute has-checked:before:inset-y-1 has-checked:before:left-0 " <>
        "has-checked:before:w-0.5 has-checked:before:rounded-full has-checked:before:bg-ink"

  @doc """
  The classes of a row or a rail entry that can be the current or the
  selected one (docs/design/STYLE.md, State): a leading ink bar, 3 px in
  nav (`:nav`) and 2 px on a row (`:row`). It lights through ARIA, from
  app.css's `current` variant (aria-current set to anything but false, or
  aria-selected true), so the bar and the attribute never disagree: set
  aria-current on the row, or aria-selected inside a listbox, and nothing
  else. The row keeps its hover tint, which never draws a bar.

      <.link patch={@href} aria-current={@open && "true"} class={["flex rounded-lg", current_bar(:row)]}>
  """
  @spec current_bar(:nav | :row) :: String.t()
  def current_bar(:nav),
    do:
      "relative current:before:absolute current:before:inset-y-1.5 current:before:left-0 " <>
        "current:before:w-0.75 current:before:rounded-full current:before:bg-ink"

  def current_bar(:row),
    do:
      "relative current:before:absolute current:before:inset-y-1 current:before:left-0 " <>
        "current:before:w-0.5 current:before:rounded-full current:before:bg-ink"

  @doc """
  The loading mark: a ring that turns while something runs. It is
  aria-hidden, so the words beside it carry the state, and it stands still
  under reduced motion. `size` is `"sm"` (12 px), `"md"` (14 px) or
  `"lg"` (16 px); `tone` is `:ink` or `:on_safe`, on a toast.
  """
  attr :size, :string, default: "sm", values: ~w(sm md lg)
  attr :tone, :atom, default: :ink, values: [:ink, :on_safe]
  attr :class, :any, default: nil

  def spinner(assigns) do
    ~H"""
    <span
      aria-hidden="true"
      data-spinner
      class={[
        "inline-block shrink-0 rounded-round border-2 motion-safe:animate-spin-slow",
        spinner_size(@size),
        spinner_tone(@tone),
        @class
      ]}
    />
    """
  end

  defp spinner_size("sm"), do: "size-3"
  defp spinner_size("md"), do: "size-3.5"
  defp spinner_size("lg"), do: "size-4"

  defp spinner_tone(:ink), do: "border-line-strong border-t-ink"
  defp spinner_tone(:on_safe), do: "border-safe-wash-hover border-t-safe-canvas"

  @doc """
  A meter: how much of something is used, as a fill on a well track
  (ontic.web.shell.req.usage_page). `value` runs from 0 to 100. `mark`,
  when given, draws a tick at that percent, such as how much of a quota
  window has passed, so a fill past the tick reads ahead of pace; a
  raised cutout rings the tick so it holds against any fill. `tone`
  picks the fill: `:quiet` (graphite) at rest, `:ink` for what needs a
  look, `:stuck` for what is used up. The words beside it carry the
  state, so it never stands on color alone; it carries role meter with
  its value for screen readers.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :value, :any, required: true, doc: "percent used, 0 to 100"
  attr :mark, :any, default: nil, doc: "percent where the pace tick sits"
  attr :tone, :atom, default: :quiet, values: [:quiet, :ink, :stuck]

  attr :size, :atom,
    default: :sm,
    values: [:line, :sm, :md],
    doc: ":md draws the taller track a lead row takes, :line the thin one inside a row of text"

  attr :class, :any, default: nil

  def meter(assigns) do
    assigns =
      assign(assigns, value: percent(assigns.value), mark: assigns.mark && percent(assigns.mark))

    ~H"""
    <span
      id={@id}
      role="meter"
      aria-label={@label}
      aria-valuemin="0"
      aria-valuemax="100"
      aria-valuenow={round(@value)}
      data-tone={@tone}
      class={[
        "relative block w-full rounded-full group-aria-expanded:bg-graphite",
        meter_track(@size),
        @class
      ]}
    >
      <%!-- Inside a trigger lit ink while its popover is open, the fill and
           the tick go canvas so they hold against the ink. --%>
      <span
        data-fill
        class={[
          "absolute inset-y-0 left-0 rounded-full group-aria-expanded:bg-canvas",
          meter_fill(@tone)
        ]}
        style={"width: #{@value}%"}
      />
      <span
        :if={@mark}
        data-mark
        aria-hidden="true"
        class={["absolute -translate-x-1/2", meter_mark(@size)]}
        style={"left: #{@mark}%"}
      />
    </span>
    """
  end

  @doc """
  A quota window as a compact gauge (ontic.web.threads.req.composer_quota):
  a `meter/1` on a w-16 track with the window's pace tick, the share used
  in tabular figures, the window's short name ("5h", "7d") and, with
  `reset`, when it resets through `Ontic.Stamp.stamp/2` ("Tue 21:00",
  "14:00"). The fill and the share read `Ontic.Usage.Pace.tone/1`: ink
  near a limit or ahead of pace, stuck-ink once used up. It never says
  the window in a sentence: the gauge is the words.

  `window` is a window map as `Ontic.Usage.windows/1` gives it.
  `variant={:inline}` is the composer toolbar's: an 8-step track and no
  reset, inside a button.
  """
  attr :id, :string, required: true
  attr :window, :map, required: true
  attr :reset, :boolean, default: true
  attr :variant, :atom, default: :row, values: [:row, :inline]
  attr :class, :any, default: nil

  def quota_meter(assigns) do
    window = assigns.window
    tone = Ontic.Usage.Pace.tone(window)

    assigns =
      assign(assigns,
        tone: tone,
        used: Ontic.Usage.Pace.percent(window) || 100,
        mark: window[:state] in [:ok, :blocked] && is_number(window[:elapsed]) && window.elapsed,
        name: window.window,
        ends_at: assigns.reset && window[:ends_at]
      )

    ~H"""
    <span
      id={@id}
      data-quota-meter
      data-level={Ontic.Usage.Pace.level(@window)}
      class={["inline-flex min-w-0 items-center gap-1.5 text-meta tabular-nums", @class]}
    >
      <span class={["shrink-0", if(@variant == :inline, do: "w-8", else: "w-16")]}>
        <.meter
          id={@id <> "-bar"}
          label={@name <> " used"}
          value={@used}
          mark={@mark}
          tone={@tone}
        />
      </span>
      <%!-- Inside an open trigger's ink fill the words go canvas. --%>
      <span class={[
        "font-semibold group-aria-expanded:text-canvas",
        if(@tone == :stuck, do: "text-stuck-ink", else: "text-ink")
      ]}>
        {@used}%
      </span>
      <span
        class={[
          "group-aria-expanded:text-canvas",
          if(@tone == :stuck, do: "text-stuck-ink", else: "text-ink-2")
        ]}
        data-quota-window
      >
        {@name}
      </span>
      <span :if={@ends_at} data-reset class="whitespace-nowrap text-graphite">
        Resets {Ontic.Stamp.stamp(@ends_at)}
      </span>
    </span>
    """
  end

  # Inner plates first, the tallest, then smaller ones outward.
  @plates [{6, 2, 12}, {4.5, 2.75, 10.5}, {3, 3.5, 9}, {1.5, 4.25, 7.5}, {0, 5, 6}]
  @weights Enum.map(1..5, fn step ->
             plates =
               Enum.flat_map(Enum.take(@plates, step), fn {x, y, height} ->
                 for left <- [x, 15 - x], do: "M#{left} #{y}h1v#{height}h-1Z"
               end)

             {step, Enum.join(["M0 7.5h16v1H0Z" | plates])}
           end) ++
             [
               {6, "M0 7h16v2H0Z M0 4h2v8H0Z M3 2h4v12H3Z M9 2h4v12H9Z M14 4h2v8h-2Z"},
               {7, "M0 7h16v2H0Z M0 4h2V2h5v12H2v-2H0Z M9 2h5v2h2v8h-2v2H9Z"}
             ]

  @doc """
  The effort marks' sprite: one barbell symbol per weight, `o-effort-1` to
  `o-effort-7`, drawn once in the root layout so each `effort_glyph/1` is a
  `<use>` and a composer's effort menu adds two nodes per level.
  """
  def effort_sprite(assigns) do
    assigns = assign(assigns, :weights, @weights)

    ~H"""
    <svg
      id="ontic-effort-sprite"
      aria-hidden="true"
      width="0"
      height="0"
      class="pointer-events-none absolute size-0 overflow-hidden"
    >
      <defs>
        <symbol :for={{n, path} <- @weights} id={"o-effort-#{n}"} viewBox="0 0 16 16">
          <path d={path} />
        </symbol>
      </defs>
    </svg>
    """
  end

  @doc """
  The effort mark: one to five plates a side from Low through Max, then
  wider plates for Ultra and solid stacks for Persistent. Default
  draws the level it resolves to (`Ontic.Harness.Models.default_effort/3`),
  and three plates when that is unknown. It is decoration beside the level's
  words, so it is aria-hidden and takes the icon color from its parent.
  It references the symbol `effort_sprite/1` draws.
  """
  attr :level, :any, default: nil, doc: "an effort level, or nil when unknown"
  attr :class, :any, default: "size-3.5"

  def effort_glyph(assigns) do
    assigns = assign(assigns, plates: plates(assigns.level))

    ~H"""
    <svg
      viewBox="0 0 16 16"
      fill="currentColor"
      aria-hidden="true"
      data-effort-glyph
      data-plates={@plates}
      class={["shrink-0", @class]}
    >
      <use href={"#o-effort-#{@plates}"} />
    </svg>
    """
  end

  @doc """
  The Daybreak mark: a sun half over the horizon, beside each model the login can use
  Codex's Daybreak with and on the composer's toggle. It is decoration beside words, so
  it is aria-hidden and takes the color of its parent.
  """
  attr :class, :any, default: "size-3.5"

  def daybreak_glyph(assigns) do
    ~H"""
    <svg
      viewBox="0 0 16 16"
      fill="none"
      stroke="currentColor"
      stroke-width="1.5"
      stroke-linecap="round"
      aria-hidden="true"
      data-daybreak-glyph
      class={["shrink-0", @class]}
    >
      <path d="M4.75 10.5a3.25 3.25 0 0 1 6.5 0Z" fill="currentColor" stroke="none" />
      <path d="M8 2.75v1.75M3.4 5.1l1.2 1.2M12.6 5.1l-1.2 1.2M1.5 10.5h1M13.5 10.5h1M3 13.25h10" />
    </svg>
    """
  end

  defp plates(level) do
    case to_string(level || "") do
      "low" -> 1
      "medium" -> 2
      "xhigh" -> 4
      "max" -> 5
      "ultra" -> 6
      "persistent" -> 7
      _high_or_unknown -> 3
    end
  end

  defp percent(n) when is_number(n), do: (n / 1) |> max(0.0) |> min(100.0) |> Float.round(1)
  defp percent(_other), do: 0.0

  defp meter_track(:line), do: "h-0.75 bg-line-strong"
  defp meter_track(:sm), do: "h-1.5 bg-well"
  defp meter_track(:md), do: "h-2 bg-well"

  defp meter_mark(:line), do: "-inset-y-0.75 w-px bg-ink-2"

  defp meter_mark(_size),
    do:
      "-inset-y-1 w-0.5 rounded-full bg-ink-2 ring-2 ring-raised group-aria-expanded:bg-canvas group-aria-expanded:ring-ink"

  defp meter_fill(:quiet), do: "bg-graphite"
  defp meter_fill(:ink), do: "bg-ink"
  defp meter_fill(:stuck), do: "bg-stuck-ink"

  @doc "A keyboard shortcut shown alongside a control."
  slot :inner_block, required: true

  def kbd(assigns) do
    ~H"""
    <kbd class="shrink-0 whitespace-nowrap rounded bg-well px-1.5 text-caption text-ink-2">
      {render_slot(@inner_block)}
    </kbd>
    """
  end

  @doc """
  A shortcut's key (`OnticWeb.Shortcuts`) as this keyboard names it: ⌘ on a Mac, Ctrl elsewhere.
  `action` draws the key that action has now. With `hint` it stands beside a control, and a
  device without a keyboard shows none.
  """
  attr :key, :string, default: nil
  attr :action, :string, default: nil
  attr :hint, :boolean, default: false

  def shortcut_key(assigns) do
    assigns = assign(assigns, :key, assigns.key || Shortcuts.key(assigns.action))

    ~H"""
    <kbd
      class={[
        "shrink-0 whitespace-nowrap rounded bg-well px-1.5 text-ink-2",
        if(@hint, do: "hidden text-caption pointer-fine:inline", else: "text-meta")
      ]}
      phx-no-format
    ><span class="pc-keys:hidden">{Shortcuts.words(@key, :mac)}</span><span class="hidden pc-keys:inline">{Shortcuts.words(@key, :pc)}</span></kbd>
    """
  end

  @doc """
  A part of a form that folds under its label. `detail` says what it holds while it is closed.
  """
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :detail, :string, default: nil, doc: "what it holds, while it is closed"
  attr :open, :boolean, default: false, doc: "how it starts; the browser holds it after that"
  slot :inner_block, required: true

  def fold(assigns) do
    ~H"""
    <details id={@id} open={@open} phx-mounted={JS.ignore_attributes("open")} class="min-w-0">
      <summary class="flex min-h-(--o-hit) min-w-0 cursor-pointer list-none items-center gap-1.5 text-meta font-semibold text-ink-2 hover:text-ink desk:min-h-(--o-control-sm) [&::-webkit-details-marker]:hidden">
        <.icon
          name="hero-chevron-right-micro"
          class="-ml-1 size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) [details[open]>summary>&]:rotate-90"
        />
        <span class="shrink-0">{@label}</span>
        <span
          :if={@detail}
          data-detail
          class="min-w-0 truncate font-regular text-graphite [details[open]>summary>&]:hidden"
        >
          {@detail}
        </span>
      </summary>
      <div class="pt-2 pb-3">{render_slot(@inner_block)}</div>
    </details>
    """
  end

  @doc """
  A tap disclosure: a tertiary button that shows and hides the element
  `controls` names, with aria-expanded and aria-controls, its words
  flipping from `show` to `hide` unless a slot supplies a fixed label. The
  panel starts `hidden`. The toggle runs in the browser and survives a patch.
  """
  attr :id, :string, required: true
  attr :controls, :string, required: true, doc: "the id of the panel it shows"
  attr :show, :string, default: "Show breakdown"
  attr :hide, :string, default: "Hide breakdown"
  attr :display, :string, default: "block", doc: "the panel's display while shown"
  attr :sync, :string, default: nil, doc: "optional synced trigger selector"
  attr :class, :any, default: nil
  slot :inner_block

  def disclosure_button(assigns) do
    toggle = JS.toggle(to: "#" <> assigns.controls, display: assigns.display)

    toggle =
      if assigns.inner_block == [],
        do: JS.toggle(toggle, to: "#" <> assigns.id <> " [data-word]", display: "inline"),
        else: toggle

    toggle =
      if assigns.sync do
        toggle
        |> JS.toggle_attribute({"aria-expanded", "true", "false"}, to: assigns.sync)
        |> JS.toggle(to: assigns.sync <> " [data-pipe-word]", display: "inline")
      else
        toggle
      end

    assigns =
      assign(assigns, :toggle, JS.toggle_attribute(toggle, {"aria-expanded", "true", "false"}))

    ~H"""
    <.button
      id={@id}
      type="button"
      intent={:tertiary}
      size="xs"
      aria-expanded="false"
      aria-controls={@controls}
      phx-click={@toggle}
      class={@class}
    >
      <%= if @inner_block == [] do %>
        <span data-word>{@show}</span><span data-word class="hidden">{@hide}</span>
      <% else %>
        {render_slot(@inner_block)}
      <% end %>
    </.button>
    """
  end

  @doc """
  The chips that ride above a composer's field until the next send
  (ontic.web.threads.req.composer_chips): a quote wears its author's mark,
  the owner's initials or the agent's `mark`, and reads the author's name and
  the excerpt in quotation marks; a file reads its name and size, a diff
  line its place. Each has a Remove button that `remove` sends with the
  chip's id (`phx-value-id`), on a click, Enter, Space or Backspace.
  `upload` draws the files still uploading with their progress or error
  and a Remove that sends `cancel` with the entry's ref.

  A file secret-scan did not read (a PDF, a video, an archive, very long
  text) carries the quiet lamp Not scanned, and a text file whose secrets were
  cut out reads Secrets removed. With a PDF on a `harness` other than Claude,
  one line under the chips says only Claude reads PDFs.
  """
  attr :id, :string, default: "composer-chips"
  attr :chips, :list, required: true, doc: "`Ontic.Composer.Chip` structs"
  attr :upload, :any, default: nil, doc: "the files' `Phoenix.LiveView.UploadConfig`"
  attr :harness, :atom, default: nil
  attr :mark, :any, default: nil, doc: "the agent's mark, which a quote of its reply wears"
  attr :remove, :string, default: "chip-remove"
  attr :cancel, :string, default: "cancel_file"

  def composer_chips(assigns) do
    assigns =
      assign(assigns,
        uploading: (assigns.upload && assigns.upload.entries) || [],
        pdf_note?:
          assigns.harness not in [nil, :claude] and
            Enum.any?(assigns.chips, &(&1.kind == :file and &1.meta.mime == "application/pdf"))
      )

    ~H"""
    <div :if={@chips != [] or @uploading != []} id={@id} class="contents">
      <ul class="contents" aria-label="Quotes and files">
        <li
          :for={chip <- @chips}
          id={"chip-" <> chip.id}
          data-chip={chip.kind}
          class="flex min-w-0 max-w-full items-center gap-2 rounded-lg border border-edge bg-raised py-1 pr-1 pl-2.5"
        >
          <.chip_mark chip={chip} mark={@mark} />
          <span data-words class="grid min-w-0 gap-0.5">
            <span class="truncate text-meta font-semibold text-ink">{chip.label}</span>
            <span class="flex min-w-0 items-center gap-2 text-caption text-graphite">
              <span class="truncate">{chip_detail(chip)}</span>
              <.chip_scan :if={chip.kind == :file} scan={chip.meta[:scan]} />
            </span>
          </span>
          <.icon_button
            id={"chip-remove-" <> chip.id}
            icon="hero-x-mark"
            label={chip_remove_label(chip)}
            size="sm"
            phx-click={@remove}
            phx-keydown={@remove}
            phx-key="Backspace"
            phx-value-id={chip.id}
          />
        </li>
        <li
          :for={entry <- @uploading}
          data-uploading-file
          class="flex min-w-0 max-w-full items-center gap-2 rounded-lg border border-edge bg-raised py-1 pr-1 pl-2.5"
        >
          <.icon name="hero-document" class="size-4 shrink-0 text-icon" />
          <span data-words class="grid min-w-0 gap-1">
            <span class="truncate text-meta font-semibold text-ink">{entry.client_name}</span>
            <.upload_percent :if={upload_errors(@upload, entry) == []} entry={entry} />
            <span
              :for={error <- upload_errors(@upload, entry)}
              role="alert"
              class="text-caption text-stuck-ink"
            >
              {Ontic.Attachments.file_message(error)}
            </span>
            <progress
              :if={upload_errors(@upload, entry) == []}
              max="100"
              value={entry.progress}
              aria-label={"Upload #{entry.client_name}"}
              class="max-w-full"
            />
          </span>
          <.icon_button
            icon="hero-x-mark"
            label={"Remove #{entry.client_name}"}
            size="sm"
            phx-click={@cancel}
            phx-value-ref={entry.ref}
          />
        </li>
      </ul>
      <p :if={@pdf_note?} id={@id <> "-pdf-note"} class="px-1 text-caption text-ink-2">
        Only Claude reads PDFs. Switch to Claude, or attach the text instead.
      </p>
    </div>
    """
  end

  attr :entry, :any, required: true, doc: "a `Phoenix.LiveView.UploadEntry`"

  @doc "How much of a file is sent, on the line where a chip says Preparing before and its size after."
  def upload_percent(assigns) do
    ~H"""
    <span class="text-caption text-graphite tabular-nums" aria-hidden="true">
      {@entry.progress}%
    </span>
    """
  end

  attr :scan, :atom, default: nil

  defp chip_scan(%{scan: :unscanned} = assigns) do
    ~H"""
    <OnticWeb.ShellComponents.lamp
      kind="quiet"
      variant={:text}
      data-scan="unscanned"
      title="Not checked for secrets"
    >
      Not scanned
    </OnticWeb.ShellComponents.lamp>
    """
  end

  defp chip_scan(%{scan: :redacted} = assigns) do
    ~H"""
    <OnticWeb.ShellComponents.lamp kind="quiet" variant={:text} data-scan="redacted">
      Secrets removed
    </OnticWeb.ShellComponents.lamp>
    """
  end

  defp chip_scan(assigns), do: ~H""

  attr :chip, :any, required: true
  attr :mark, :any, default: nil

  # A quote wears its author's mark (docs/design/STYLE.md, Identity marks);
  # a file or a diff line, the icon for its kind.
  defp chip_mark(%{chip: %{kind: :quote, meta: %{by: :owner}}} = assigns) do
    ~H"""
    <.who actor={:owner} class="shrink-0" />
    """
  end

  # A quote carried from another thread wears its own agent's mark, never
  # the composer's.
  defp chip_mark(%{chip: %{kind: :quote}} = assigns) do
    ~H"""
    <.agent_mark
      mark={@chip.meta[:mark] || @mark || :unknown}
      harness={@chip.meta[:harness]}
      size={20}
    />
    """
  end

  defp chip_mark(assigns) do
    ~H"""
    <.icon name={chip_icon(@chip)} class="size-4 shrink-0 text-icon" />
    """
  end

  defp chip_icon(%{kind: :diff_line}), do: "hero-code-bracket"
  defp chip_icon(%{kind: :output}), do: "hero-command-line"
  defp chip_icon(%{kind: :page}), do: "hero-camera"
  defp chip_icon(%{kind: :element}), do: "hero-cursor-arrow-rays"
  defp chip_icon(%{kind: :file, meta: %{mime: mime}}), do: file_icon(mime)

  defp chip_detail(%{kind: :file, meta: %{bytes: bytes}}), do: size_label(bytes)

  defp chip_detail(%{kind: :quote, body: body}), do: "“" <> first_line(body) <> "”"

  defp chip_detail(%{kind: :element, body: body, meta: meta}),
    do: if(body in [nil, ""], do: meta.name, else: meta.name <> ": " <> first_line(body))

  # How the page stood when they snapped it, and that a page loaded again for
  # its picture may differ from what they saw.
  defp chip_detail(%{kind: :page, meta: %{viewport: %{w: w}, theme: theme, fresh: fresh?}}),
    do: "#{w} px, #{theme}" <> if(fresh?, do: " (reloaded)", else: "")

  defp chip_detail(%{kind: :output, meta: %{lines: 1}}), do: "last line"
  defp chip_detail(%{kind: :output, meta: %{lines: lines}}), do: "last #{lines} lines"
  defp chip_detail(%{body: body}) when is_binary(body), do: first_line(body)
  defp chip_detail(_chip), do: ""

  defp first_line(body),
    do: body |> String.split(~r/\R/, trim: true) |> List.first("") |> String.slice(0, 120)

  defp chip_remove_label(%{kind: :quote, label: label}), do: "Remove the quote from #{label}"

  defp chip_remove_label(%{kind: :element, label: label}),
    do: "Remove the comment on #{label}"

  defp chip_remove_label(%{kind: :output, label: label}), do: "Remove the output of #{label}"
  defp chip_remove_label(%{label: label}), do: "Remove #{label}"

  @doc "The icon for a file of type `mime`."
  def file_icon("text/plain"), do: "hero-document-text"
  def file_icon("video/" <> _), do: "hero-film"
  def file_icon("audio/" <> _), do: "hero-musical-note"
  def file_icon(_mime), do: "hero-document"

  @doc "A byte count as they read it: 512 B, 34.1 KB, 2.3 MB, 1.8 GB."
  def size_label(bytes) when bytes < 1_000, do: "#{bytes} B"
  def size_label(bytes) when bytes < 1_000_000, do: "#{Float.round(bytes / 1_000, 1)} KB"
  def size_label(bytes) when bytes < 1_000_000_000, do: "#{Float.round(bytes / 1_000_000, 1)} MB"
  def size_label(bytes), do: "#{Float.round(bytes / 1_000_000_000, 1)} GB"

  defp knob(true, _disabled), do: "size-5 translate-x-5.5 bg-knob shadow-knob"
  defp knob(false, true), do: "size-5 translate-x-0.5 bg-switch-edge"
  defp knob(false, false), do: "size-3.5 translate-x-1.25 bg-switch-edge"
end
