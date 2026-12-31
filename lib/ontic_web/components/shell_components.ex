defmodule OnticWeb.ShellComponents do
  @moduledoc """
  The frame every page in `live_session :ontic` sits in (ontic.web.shell):
  the rail on desktop, the tab bar and the More sheet on the phone, page_head
  with crumbs, the page and settings_page frames, the reconnect and
  default-look banners of the top stack, the
  theme segment and the look's style element. The toasts live in
  `OnticWeb.Components.Surfaces`. The rail, the tab bar and the More sheet render from
  `OnticWeb.Nav.places/0` and from no other list.

  Every control that must survive a bad look (the toasts and their Undo, the
  reconnect banner, the default-look banner and link) draws its colors only
  from the seed-only --o-safe-* tokens (ontic.look.req.safe_scope_controls).
  """
  use OnticWeb, :html

  alias Ontic.Agents.Presence
  alias OnticWeb.{Nav, PaletteComponents, Preferences}

  @doc "What the owner reads after they archived the agent `name` and `threads` left the sidebar with it."
  @spec archived_agent(String.t(), non_neg_integer()) :: String.t()
  def archived_agent(name, 0), do: "Archived #{name}."
  def archived_agent(name, 1), do: "Archived #{name}. 1 thread left the sidebar with it."
  def archived_agent(name, n), do: "Archived #{name}. #{n} threads left the sidebar with it."

  attr :id, :string, required: true
  attr :class, :string, required: true

  def history_buttons(assigns) do
    ~H"""
    <div id={@id} class={["flex items-center", @class]} phx-hook="HistoryButtons" phx-update="ignore">
      <.icon_button
        :for={
          {action, icon, key} <- [
            {"Back", "hero-arrow-left", "["},
            {"Forward", "hero-arrow-right", "]"}
          ]
        }
        id={"#{@id}-#{String.downcase(action)}"}
        data-history={String.downcase(action)}
        icon={icon}
        label={action}
        title={"#{action} (⌘#{key})"}
        size="sm"
        disabled
      />
    </div>
    """
  end

  @doc "The name the owner knows this machine by (`Ontic.Instances.name/0`)."
  @spec instance_name() :: String.t()
  def instance_name, do: Ontic.Instances.name()

  @doc """
  The page's look: exactly one `style#ontic-look` holding the compiled CSS,
  rendered raw so a quoted font family keeps its quotes.
  """
  attr :look, :map, required: true

  def look_style(assigns) do
    ~H"""
    <style id="ontic-look" phx-hook="LookStyle">
      <%= raw(@look.css) %>
    </style>
    """
  end

  @doc """
  The desktop rail, `OnticWeb.Rail`: a live component, so it keeps the
  thread rows, the projects and the counts it read across
  the page's renders, and the Shell hook sends it new rows when a thread
  changes (ontic.web.shell.req.live_rail). With no `threads` given, it
  reads them when it mounts (`OnticWeb.Live.Shell.threads/0`).
  """
  attr :nav_active, :any, required: true
  attr :look_version, :integer, default: nil
  attr :waiting, :integer, default: 0

  attr :threads, :any,
    default: nil,
    doc:
      "rows per group key (needs-you, working, quiet), as OnticWeb.Live.Shell.threads/0 gives them"

  def rail(assigns) do
    ~H"""
    <div id="rail-frame" class="relative hidden min-h-0 shrink-0 desk:flex">
      <.live_component
        module={OnticWeb.Rail}
        id="rail"
        nav_active={@nav_active}
        look_version={@look_version}
        waiting={@waiting}
        threads={@threads}
      />
    </div>
    <.live_component module={OnticWeb.UpdateRow} id="update-row" />
    """
  end

  @doc """
  The button that hides and shows the desk's sidebar
  (ontic.web.shell.req.hide_sidebar), at the left end of every page's head.
  It works in the browser alone: the `.Sidebar` hook marks the document root
  (`data-sidebar`), keeps the choice in localStorage (ontic:sidebar), which
  assets/js/boot.js puts back before the first paint, and slides the rail. While the sidebar is
  away the button carries what waits on the owner (`waiting`), the number of the rail's Home row.
  It stands one layer over a thread's sticky header, which starts after it, and under the menus. `toggle_sidebar/1`
  and Cmd+S do the same.
  """
  attr :waiting, :integer, default: 0

  def sidebar_button(assigns) do
    ~H"""
    <.icon_button
      id="sidebar-toggle"
      icon="hero-bars-3-center-left"
      label="Hide sidebar"
      title="Hide sidebar"
      phx-hook=".Sidebar"
      phx-mounted={JS.ignore_attributes(["aria-label", "title"])}
      class="absolute top-2.5 left-2.5 layer-fold max-desk:hidden phone-side:hidden"
    >
      <:badge>
        <span
          id="sidebar-count"
          class="pointer-events-none absolute -top-2 -right-2 inline-flex not-in-data-[sidebar=hidden]:hidden"
        >
          <.badge :if={@waiting > 0} size={:sm}>{@waiting}</.badge>
        </span>
      </:badge>
    </.icon_button>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Sidebar">
      const root = document.documentElement
      const mac = () => /mac|iphone|ipad|ios/i.test(navigator.userAgentData?.platform || navigator.platform || "")
      const hidden = () => root.dataset.sidebar === "hidden"
      export default {
        mounted() {
          this.toggle = () => this.flip()
          this.el.addEventListener("click", this.toggle)
          window.addEventListener("ontic:toggle-sidebar", this.toggle)
          this.count = this.el.querySelector("#sidebar-count")
          this.counted = new MutationObserver(() => this.say())
          this.counted.observe(this.count, {childList: true, characterData: true, subtree: true})
          this.say()
        },
        updated() { this.say() },
        destroyed() {
          this.counted.disconnect()
          window.removeEventListener("ontic:toggle-sidebar", this.toggle)
        },
        say() {
          const what = hidden() ? "Show sidebar" : "Hide sidebar"
          const n = hidden() && this.count.textContent.trim()
          const name = n ? what + ", " + n + " waiting on you" : what
          const title = what + (mac() ? " (⌘ S)" : " (Ctrl+S)")
          if (this.el.getAttribute("aria-label") !== name) this.el.setAttribute("aria-label", name)
          if (this.el.title !== title) this.el.title = title
        },
        flip() {
          // The phone has no sidebar and draws no button.
          if (!this.el.getClientRects().length) return
          const rail = document.getElementById("rail")
          const away = !hidden()
          const back = this.place()
          if (away) root.dataset.sidebar = "hidden"
          else delete root.dataset.sidebar
          try {
            if (away) localStorage.setItem("ontic:sidebar", "hidden")
            else localStorage.removeItem("ontic:sidebar")
          } catch (_) {}
          // What held the keyboard in the sidebar is out of sight now.
          if (away && rail?.contains(document.activeElement) && !document.activeElement.closest("#rail-toolbar")) this.el.focus()
          back()
          this.say()
          this.slide(rail, away)
        },
        // The page takes its new width at once, so a long thread is laid out one time, and the
        // rail slides under its toolbar, over the page. With reduced motion nothing moves.
        slide(rail, away) {
          for (const motion of this.sliding || []) motion.cancel()
          const width = rail?.offsetWidth || 0
          const css = getComputedStyle(root)
          const time = css.getPropertyValue("--o-dur-enter").trim()
          const ms = parseFloat(time) * (time.endsWith("ms") ? 1 : 1000)
          if (!width || !(ms > 0) || matchMedia("(prefers-reduced-motion: reduce)").matches) return
          const timing = {duration: ms, easing: css.getPropertyValue("--o-ease-out").trim() || "ease-out"}
          const play = (el, shown, gone) => el.animate(away ? [shown, gone] : [gone, shown], timing)
          const bar = document.getElementById("rail-toolbar")
          const edge = right => ({clipPath: "inset(0 " + right + "px 0 " + -bar.offsetWidth + "px)"})
          const lifted = {zIndex: 1}
          // A wrapper with no box of its own does not move, so what it holds does.
          const boxes = el => getComputedStyle(el).display === "contents" ? [...el.children].flatMap(boxes) : [el]
          this.sliding = [
            play(rail, edge(0), edge(width)),
            play(rail.parentElement, lifted, lifted),
            play(bar, lifted, lifted),
            ...[...rail.children].filter(el => el !== bar).flatMap(boxes)
              .map(el => play(el, {transform: "none"}, {transform: "translateX(" + -width + "px)"}))
          ]
        },
        // Keeps what they read where it stands while its lines break anew. A thread does so itself.
        place() {
          const main = document.getElementById("main")
          if (!main || main.scrollTop <= 0 || document.getElementById("entries")) return () => {}
          const box = main.getBoundingClientRect()
          const row = [...main.querySelectorAll("h1, h2, h3, p, li, tr, pre, article")].find(el => {
            const at = el.getBoundingClientRect()
            return at.height > 0 && at.top >= box.top && at.top < box.bottom
          })
          if (!row) return () => {}
          const top = row.getBoundingClientRect().top
          main.style.overflowAnchor = "none"
          return () => {
            main.scrollTop += row.getBoundingClientRect().top - top
            requestAnimationFrame(() => { main.style.overflowAnchor = "" })
          }
        }
      }
    </script>
    """
  end

  @doc "Hides or shows the desk's sidebar, as `sidebar_button/1` does."
  @spec toggle_sidebar(JS.t()) :: JS.t()
  def toggle_sidebar(js \\ %JS{}), do: JS.dispatch(js, "ontic:toggle-sidebar", to: "body")

  @doc """
  One thread row, the rail's and /threads' alike
  (ontic.web.threads.req.thread_lists, ontic.web.shell.req.presence_ring):
  the agent's mark with its presence ring and harness badge, 40 px on
  /threads and 32 px in the desk rail (`size`), in a slot as tall as a
  40 px mark, so the text edge and a group's elbow never move; the name
  in `[data-name]` (a worker's ticket title, its ref muted after, which
  wraps out of sight when the title needs the line, so a ref never takes
  a title's room),
  the presence word in `[data-word]`, and the orange count in a badge,
  `#<id>-count`, on every row that has one. A row from another of
  the owner's machines (`instance`) carries that machine's `<.instance_tag>`
  on its second line, before the presence word, so its name keeps the
  row's width; while that machine is out of reach (`offline`) a calm
  lamp, `last_heard/1`, takes the word's place.
  A chat thread with a reply the owner has not read (`unread?`) draws an ink
  dot, `#<id>-unread`, after its name in semibold, except while it is the
  open row (`active`) (ontic.web.shell.req.attention_flow). A thread
  the owner pinned (`pinned?`) draws a pin, `[data-pinned]`, right after its name, and one
  an agent started (`by`) says which after its state (ontic.web.shell.req.thread_pins).
  A row that shows the count
  drops the orange ring; a stuck row shows the red ring alone. A working
  row's second line holds still: the machine's tag and a worker's
  ref, PR and checks, with no time and nothing about the step it is on. Hovering the title
  says the ref or the project
  (ontic.web.shell.req.presence_words). `say_working?` shows a working
  row's word, so its state never rests on the ring's color.

  The second line (`row_meta/1`, ontic.web.shell.req.row_meta) tells rows
  with one name apart: the presence word while it is Working, Waiting on
  you or Stuck, when the thread was last active (`Ontic.Stamp.stamp/2`,
  `[data-stamp]`) and the project it belongs to (`[data-project]`). Idle
  and Off are for screen readers only, since the time says as much.

  In the desk rail a quiet row (`compact_row?/2`: Idle or Off, with no
  count) is drawn closer, `[data-compact]`: a 20 px mark
  in the same slot width, so the text edge holds, and its name in regular
  ink-2 (medium ink while current), quieter than the rows that need a
  look. Home (`pinned`), which wears an `icon` and no agent's mark, keeps the full row
  (ontic.web.shell.req.rail).

  A row whose session has used 100,000 tokens or more (`tokens`) draws its
  size, "142k" (`Ontic.Tokens.short/1`), at the right end of the name line
  before the unread dot, `[data-tokens]`, except while the
  orange count shows (ontic.web.shell.req.rail_tokens). A narrow rail
  keeps the size and time in the accessible name and hover title.
  """
  attr :row, :map, required: true, doc: "slug, label, sub, mark; ref, presence, harness, count"
  attr :link, :list, required: true, doc: "[navigate: path] or [patch: path]"
  attr :active, :boolean, default: false
  attr :id, :string, default: nil

  attr :instance, :string,
    default: nil,
    doc: "the other machine it runs on, tagged after its name"

  attr :offline, :boolean, default: false, doc: "its machine is out of reach"
  attr :size, :integer, default: 40, values: [32, 40], doc: "the mark's size: 32 in the desk rail"
  attr :pinned, :boolean, default: false, doc: "Home at the rail's top"

  def thread_row(assigns) do
    row = assigns.row
    count = row[:count] || 0
    row = if row[:ref] == row.label, do: %{row | label: short_ref(row.label)}, else: row

    assigns =
      assign(assigns,
        row: row,
        id: assigns.id || "thread-row-" <> row.slug,
        count: count,
        ring: if(count > 0 and row[:presence] == :waiting, do: nil, else: row[:presence]),
        ref: if(short_ref(row[:ref]) != row.label, do: short_ref(row[:ref])),
        title: row_title(row),
        working?: row[:presence] == :working and row[:say_working?] != true,
        unread?: row[:unread?] == true and not assigns.active,
        pin?: row[:pinned?] == true,
        quiet?: row[:presence] in [:idle, :off] and row.sub == Presence.word(row.presence),
        compact?:
          not assigns.pinned and
            compact_row?(Map.put(row, :instance, assigns.instance), assigns.size),
        tokens: if(count == 0, do: row[:tokens]),
        done: if(row[:count] in [nil, 0], do: done_words(row)),
        heard?: assigns.offline and waited?(row),
        beside?: row[:from] != nil or row[:by] != nil or done_words(row) != nil,
        under?: row[:finished_at] != nil or row[:by] != nil or done_words(row) != nil,
        # The watch mark waits for a wider rail.
        tight: if(row[:presence] in [:working, :waiting], do: "@max-sm:hidden")
      )

    ~H"""
    <.nav_row
      :if={@compact?}
      {@link}
      id={@id}
      current={@active}
      size="compact"
      data-thread-row
      title={@title}
      data-presence={@row[:presence]}
      data-compact
      data-sized={@tokens != nil and !@instance and !@under?}
    >
      <span class="grid w-(--o-av-32) shrink-0 place-items-center" data-mark-slot>
        <.agent_mark
          mark={@row.mark}
          size={20}
          presence={@ring}
          harness={@row[:harness]}
          badge={false}
        />
      </span>
      <span class="flex min-w-0 flex-1 basis-20 flex-col" data-row-main>
        <span class="flex min-w-0 items-baseline gap-x-1.5 overflow-hidden" data-name>
          <span class={[
            "min-w-0 line-clamp-2 text-body-sm leading-meta",
            if(@active, do: "font-medium", else: "font-regular")
          ]}>
            {row_name(@row)}
          </span>
          <.pin_mark :if={@pin?} />
          <span
            :if={@ref}
            class="min-w-0 shrink truncate font-mono text-caption text-graphite @max-sm:hidden"
          >
            {@ref}
          </span>
        </span>
        <%!-- Another machine's row says which on a line of its own, so the name
             keeps its width. --%>
        <.machine_line :if={@instance} row={@row} instance={@instance} />
        <%!-- The time stands under the name, so the name has the row. --%>
        <span
          :if={!@instance and @under?}
          class="flex min-w-0 flex-wrap items-baseline gap-x-3 overflow-x-clip"
        >
          <.row_meta row={@row} quiet?={true} brief class="text-caption leading-caption" />
          <.started_by :if={@row[:by]} by={@row.by} class="text-caption leading-caption" />
        </span>
      </span>
      <.token_size :if={@tokens} tokens={@tokens} />
      <.guard_mark :if={(@row[:guard_count] || 0) > 0} count={@row.guard_count} />
      <.row_meta
        :if={!@instance and !@under?}
        row={@row}
        quiet?={true}
        brief
        class="text-caption leading-caption"
      />
      <.active_slot row={@row} />
      <.harness_slot harness={@row[:harness]} runs={harness_tip(@row)} />
    </.nav_row>
    <.nav_row
      :if={!@compact?}
      {@link}
      id={@id}
      current={@active}
      size="thread"
      class={@size == 32 && "min-h-13! py-1!"}
      data-thread-row
      title={@title}
      data-presence={@row[:presence]}
    >
      <span
        class={[
          "grid h-(--o-av-40) shrink-0 place-items-center",
          if(@size == 32, do: "w-(--o-av-32)", else: "w-(--o-av-40)")
        ]}
        data-mark-slot
      >
        <.icon :if={@row[:icon]} name={@row.icon} class="size-6 text-icon" />
        <.agent_mark
          :if={!@row[:icon]}
          mark={@row.mark}
          size={@size}
          presence={@ring}
          harness={@row[:harness]}
          badge={false}
        />
      </span>
      <span class="flex min-w-0 flex-1 flex-col gap-0.5" data-row-main>
        <%!-- Two lines high: a ref after a title that needs both wraps out
             of sight. --%>
        <span
          class="o-row-name flex min-w-0 flex-wrap items-baseline gap-x-1.5 overflow-hidden text-body-sm leading-meta [&:has([data-draft])]:flex-nowrap"
          data-name
        >
          <%!-- The pin keeps to the name: neither wraps away from the other. --%>
          <span class={if(@pin?, do: "flex max-w-full min-w-0 gap-x-1", else: "contents")}>
            <span
              class="max-w-full min-w-0 line-clamp-2 text-body-sm leading-meta font-semibold"
              title={@row[:ref] && @title}
            >
              {row_name(@row)}
            </span>
            <.pin_mark :if={@pin?} />
          </span>
          <span :if={@ref && !@working?} class="shrink-0 font-mono text-caption text-graphite">
            {@ref}
          </span>
        </span>
        <.act_room row={@row} />
        <%!-- Where it runs, a worker's ref, then what it does now. What does not
             fit takes the next line, so no name of a machine and no time is cut. --%>
        <span
          :if={@instance || @row[:from] || @row[:by] || @done || (@ref && @working?)}
          class={[
            "flex min-w-0 items-center",
            if(@beside?, do: "gap-x-3 overflow-x-clip", else: "gap-x-1.5"),
            (@instance || @row[:by] || @done || needs_you?(@row)) && "flex-wrap gap-y-0.5"
          ]}
        >
          <.instance_tag
            :if={@instance}
            name={@instance}
            variant={:pill}
            whole
            class={@beside? && "-mr-1.5"}
          />
          <span
            :if={@ref && @working?}
            class={[
              "min-w-0 truncate font-mono text-caption text-graphite",
              (@instance || @row[:by]) && "w-0 grow @max-sm:hidden"
            ]}
          >
            {@ref}
          </span>
          <span
            :if={@heard?}
            class="shrink-0 text-meta text-graphite"
          >
            {Presence.word(@row.was)}
          </span>
          <.last_heard :if={@heard?} at={@row[:heard_at]} />
          <.row_meta
            :if={!@heard?}
            row={Map.delete(@row, :done)}
            quiet?={(@working? and !@row[:by]) or @quiet?}
            bare={@working?}
            beside={
              cond do
                @working? or @row[:by] != nil -> nil
                @row[:from] || @done -> :alone
                @instance -> beside(@row)
                true -> nil
              end
            }
            class={["text-meta", @working? && "shrink-0"]}
          />
          <span
            :if={@row[:from]}
            class="o-row-dot flex max-w-full min-w-0 text-meta text-graphite"
            data-under
          >
            <span class="min-w-0 truncate">under {@row.from}</span>
          </span>
          <.started_by :if={@row[:by]} by={@row.by} class="text-meta" />
          <span
            :if={@done}
            class="o-row-dot max-w-full shrink-0 text-meta text-graphite tabular-nums"
            data-done
          >
            {@done}
          </span>
        </span>
        <.row_meta
          :if={!@instance and !@row[:from] and !@row[:by] and !@done and !(@ref && @working?)}
          row={@row}
          quiet?={@working? or @quiet?}
          bare={@working?}
          beside={if needs_you?(@row), do: :wrap}
          class={["text-meta", is_nil(@row.sub) && "min-h-(--o-lh-meta)"]}
        />
      </span>
      <span
        :if={@tokens || (@row[:guard_count] || 0) > 0}
        class="contents max-desk:-mx-2 max-desk:flex max-desk:shrink-0 max-desk:flex-col max-desk:items-center max-desk:gap-1"
      >
        <.token_size :if={@tokens} tokens={@tokens} />
        <.guard_mark :if={(@row[:guard_count] || 0) > 0} count={@row.guard_count} class={@tight} />
      </span>
      <.unread_dot :if={@unread?} id={@id <> "-unread"} />
      <.badge :if={@count > 0} id={@id <> "-count"}>{@count}</.badge>
      <.active_slot row={@row} />
      <.harness_slot harness={@row[:harness]} runs={harness_tip(@row)} />
    </.nav_row>
    """
  end

  @doc """
  The room in a stuck row's link for its actions and its green count
  (`.o-row-room` in app.css, ontic.web.shell.req.row_triage), between the name
  and the line of the state. It floats: it stands on the name's line where both
  fit, else on the state's, and what stands beside the link follows it there.
  """
  attr :row, :map, required: true

  def act_room(assigns) do
    ~H"""
    <span :if={@row[:presence] == :stuck} class="o-row-room" aria-hidden="true"></span>
    """
  end

  @doc """
  The harness column (ontic.web.shell.req.harness_column): one slot of one
  width at the right end of every thread row, with the harness's mark in
  its color, `[data-harness-slot]`. A row with no session yet keeps the
  slot empty, so the marks above and below it still line up. `runs`, the
  model and effort, shows beside the mark on hover and to screen readers.
  """
  attr :harness, :atom, default: nil
  attr :runs, :string, default: nil, doc: "harness_tip/1, its words on hover"

  def harness_slot(assigns) do
    ~H"""
    <span
      class="o-jump-slot relative grid w-4 shrink-0 place-items-center"
      data-harness-slot
      data-tip={@runs}
      role={@runs && "img"}
      aria-label={@runs}
    >
      <.harness_mark :if={@harness} harness={@harness} />
    </span>
    """
  end

  @doc ~s(What a row's harness mark says on hover: its model and effort, or the harness's name while Ontic knows no model.)
  @spec harness_tip(map()) :: String.t() | nil
  def harness_tip(row), do: row[:runs] || (row[:harness] && harness_text(row.harness))

  @doc """
  The room in a row's link for the green count beside it
  (`OnticWeb.RailRows.tree_buttons/1`, ontic.web.shell.req.worker_count), left of
  the harness column. Nothing while nothing works below the row.
  """
  attr :row, :map, required: true

  def active_slot(assigns) do
    ~H"""
    <span
      :if={OnticWeb.RailTree.active_count(@row) > 0}
      class="-mr-1.5 w-9 shrink-0"
      data-delegated
      aria-hidden="true"
    >
    </span>
    """
  end

  defp checks(assigns) do
    {icon, label, tone} =
      case assigns.state do
        :success -> {"hero-check-micro", "Checks passed", "text-live-ink"}
        :failure -> {"hero-x-mark-micro", "Checks failed", "text-stuck-ink"}
        :pending -> {"hero-clock-micro", "Checks pending", "text-graphite"}
      end

    assigns = assign(assigns, icon: icon, label: label, tone: tone)

    ~H"""
    <span data-checks={@state} title={@label} class={["inline-flex items-center align-middle", @tone]}>
      <.icon name={@icon} class="size-4" />
      <span class="sr-only">{@label}</span>
    </span>
    """
  end

  @doc """
  Whether a thread at rest holds a reply the owner has not read: idle or
  off, unread, with a turn that ended. Its row stays tall and reads
  Replied with the time that turn ended.
  """
  @spec replied?(map()) :: boolean()
  def replied?(row),
    do:
      row[:presence] in [:idle, :off] and row[:unread?] == true and
        match?(%DateTime{}, row[:finished_at])

  @doc "A row's name, with the @handle of a swarm's member before it (ontic.web.shell.req.swarm_rows)."
  @spec row_name(map()) :: String.t()
  def row_name(%{handle: handle, label: label}) when is_binary(handle), do: "@#{handle} #{label}"
  def row_name(row), do: row.label

  @doc "The full name and details that can give way in a narrow thread list."
  def row_title(row) do
    tokens =
      if row[:tokens] && (row[:count] || 0) == 0, do: Ontic.Tokens.short(row.tokens) <> " tokens"

    at = activity_at(row)

    [row[:ref] || row[:project], row_name(row), tokens, at && Ontic.Stamp.stamp(at)]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.join(" · ")
  end

  defp activity_at(row) do
    if replied?(row), do: row.finished_at, else: row[:shown_at] || row[:last_active_at]
  end

  attr :at, :any, required: true, doc: "nil when Ontic never heard from it"

  @doc "The calm lamp, `[data-offline]`, on a row whose machine is out of reach."
  def last_heard(assigns) do
    ~H"""
    <.lamp kind="quiet" variant={:text} class="min-w-0" data-offline>
      {if @at, do: "Last heard " <> Ontic.Stamp.stamp(@at), else: "Offline"}
    </.lamp>
    """
  end

  attr :row, :map, required: true
  attr :instance, :string, required: true

  @doc "The line under a quiet row of another machine: its tag, then `row_meta/1`."
  def machine_line(assigns) do
    ~H"""
    <span
      class={[
        "flex min-w-0 flex-wrap items-center gap-y-0.5",
        if(@row[:by], do: "gap-x-3 overflow-x-clip", else: "gap-x-1.5")
      ]}
      data-machine-line
    >
      <.instance_tag name={@instance} variant={:pill} whole class={@row[:by] && "-mr-1.5"} />
      <.last_heard :if={waited?(@row)} at={@row[:heard_at]} />
      <.row_meta
        :if={!waited?(@row)}
        row={@row}
        quiet?={@row[:presence] in [:idle, :off]}
        bare={@row[:presence] == :working}
        beside={if(is_nil(@row[:by]), do: beside(@row))}
        class="text-caption leading-caption"
      />
      <.started_by :if={@row[:by]} by={@row.by} class="text-caption leading-caption" />
    </span>
    """
  end

  # A row that needs the owner keeps the machine's name and its state whole, on
  # two lines when one is too short (ontic.web.shell.req.machine_tag).
  defp needs_you?(row), do: row[:needs?] == true or row[:presence] in [:waiting, :stuck]

  # What waited for the owner or was stuck when its machine was last heard. The strip says it
  # for the machine's other rows.
  defp waited?(row), do: row[:offline] == true and row[:was] in [:waiting, :stuck]

  defp beside(row), do: if(needs_you?(row), do: :wrap, else: :shrink)

  attr :row, :map, required: true
  attr :quiet?, :boolean, required: true, doc: "the word is for screen readers only"

  attr :bare, :boolean,
    default: false,
    doc: "the word, and a worker's PR and checks, for a row that runs"

  attr :brief, :boolean, default: false, doc: "the time alone, at the end of a one-line row"

  attr :beside, :atom,
    default: nil,
    values: [nil, :shrink, :wrap, :alone],
    doc:
      "what shares its line: after a machine's pill the project gives way, then the pill shrinks or this takes the next line; alone, what does not fit leaves whole"

  attr :class, :any, default: nil

  @doc """
  A thread's second line: its state, last activity time and project, then
  what its live session adds (ontic.web.shell.req.live_fields): why a stuck
  one ended after its word, the kind of thing a waiting one asks (`[data-ask]`,
  what it asks on hover and for screen readers) in place of the word and the
  time, and a worker's PR (`[data-pr]`) and checks. A thread at rest with an unread reply reads
  Replied and the time its last turn ended, Failed when that turn ended with an
  error, or No answer when it gave none.
  """
  def row_meta(assigns) do
    row = assigns.row
    replied? = replied?(row)
    full? = not assigns.bare and not assigns.brief
    ask = if(full?, do: row[:ask])
    quiet? = assigns.quiet? and not replied?

    assigns =
      assign(assigns,
        word: if(replied?, do: Presence.no_reply(row) || "Replied", else: row.sub),
        ask: ask,
        checks: row[:checks],
        hidden?: quiet? or ask != nil,
        # On a phone a time on 12 hours fits beside a machine's name without the word. The dot
        # on the row says that a reply is there, so Failed and No answer keep their word.
        said?:
          replied? and is_nil(Presence.no_reply(row)) and assigns.beside == :wrap and
            Ontic.Stamp.preferences().twelve?,
        # Beside a machine's name what works now needs no time.
        at:
          if(
            !assigns.bare and is_nil(ask) and
              not (row[:presence] == :working and assigns.beside == :shrink),
            do: activity_at(row)
          ),
        why: if(!replied?, do: row[:why]),
        done: if(is_nil(ask), do: done_words(row)),
        project:
          if(!assigns.bare and is_nil(ask) and is_nil(row[:from]) and is_nil(row[:by]),
            do: row[:project]
          ),
        pr: if(!assigns.brief, do: row[:pr]),
        tight: if(assigns.brief || row[:why], do: "@max-sm:hidden max-desk:hidden")
      )

    # A project with no room for a few letters wraps out of sight whole.
    whole? = assigns.beside == nil and not assigns.brief and !!assigns.project and !assigns.pr
    assigns = assign(assigns, whole?: whole?)

    # Beside a pill that wraps, a time that does not fit wraps out of sight whole.
    ~H"""
    <span
      class={[
        "flex items-baseline overflow-hidden text-graphite",
        if(@beside == :shrink, do: "min-w-min", else: "min-w-0"),
        @whole? && "max-h-lh flex-wrap",
        @beside in [:shrink, :wrap] && "grow",
        @beside in [:wrap, :alone] && is_nil(@why) && "max-h-lh flex-wrap",
        @class
      ]}
      data-meta
      phx-no-format
    ><span class={if(@hidden?, do: "sr-only", else: ["shrink-0", @said? && "max-desk:sr-only"])} data-word>{@word}</span><span
        :if={@why}
        class={if(@hidden?, do: "sr-only", else: [@beside == :shrink && "w-0 grow", "min-w-0 truncate"])}
        data-why
      >, {@why}</span><span
        :if={@ask}
        class="shrink-0 text-ink-2"
        title={"#{@ask.kind} #{@ask.text}"}
        data-ask
      ><span aria-hidden="true">{ask_word(@ask.kind)}</span><span class="sr-only">{@ask.kind} {@ask.text}</span></span><span
        :if={@at}
        class={["whitespace-pre tabular-nums", if(@brief, do: "truncate", else: "shrink-0"), @why && "@max-sm:hidden max-desk:hidden"]}
        data-when
      ><span :if={!@hidden?} class={@said? && "max-desk:hidden"} aria-hidden="true">{" · "}</span><span data-stamp>{Ontic.Stamp.stamp(@at)}</span></span><span
        :if={@done}
        class="min-w-0 truncate whitespace-pre tabular-nums"
        data-done
      ><span :if={@at || !@hidden?} aria-hidden="true">{" · "}</span>{@done}</span><span
        :if={@project}
        class={[
          @beside in [:shrink, :wrap] && "w-0 grow",
          @beside == :wrap && "desk:w-12",
          @whole? && "w-12 grow",
          "min-w-0 truncate whitespace-pre",
          @tight
        ]}
      ><span :if={@at || @done || !@hidden?} aria-hidden="true">{" · "}</span><span data-project>{@project}</span></span><span
        :if={@pr}
        class={["shrink-0 whitespace-pre tabular-nums", @tight]}
      ><span aria-hidden="true">{" · "}</span><span data-pr>PR #{@pr}</span><.checks :if={@checks} state={@checks} /></span></span>
    """
  end

  # What was finished below a row: today's, else the last week's.
  defp done_words(row) do
    case row[:done] do
      %{day: day} when day > 0 -> "#{day} done today"
      %{week: week} when week > 0 -> "#{week} done in 7 days"
      _none -> nil
    end
  end

  # A worker's ref can end in its session's UUID, which says nothing to a reader.
  defp short_ref(nil), do: nil

  defp short_ref(ref),
    do: String.replace(ref, ~r/-[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/, "")

  # The kind alone reads as a noun, not the start of a sentence.
  defp ask_word("Asks"), do: "Question"
  defp ask_word(kind), do: kind

  @doc """
  How many tokens a row's session has used, in sans figures that line up,
  quiet beside the name (ontic.web.shell.req.rail_tokens). Thread rows and
  the rail's project thread rows draw it.
  """
  attr :tokens, :integer, required: true

  def token_size(assigns) do
    ~H"""
    <span class="shrink-0 text-caption leading-meta text-graphite tabular-nums" data-tokens>
      {Ontic.Tokens.short(@tokens)}<span class="sr-only"> tokens this session</span>
    </span>
    """
  end

  # A thread guarded by active watches, PR watches or routines: a quiet clock
  # mark in icon gray before the harness slot, keeping compact rows 1 line high.
  attr :count, :integer, required: true
  attr :class, :any, default: nil

  def guard_mark(assigns) do
    ~H"""
    <span
      class={["flex shrink-0 items-center", @class]}
      data-guarded={@count}
      title={guard_label(@count)}
    >
      <.icon name="hero-clock-micro" class="size-3.5 text-icon" />
      <span class="sr-only">{guard_label(@count)}</span>
    </span>
    """
  end

  defp guard_label(1), do: "Guarded by 1 watch"
  defp guard_label(n), do: "Guarded by #{n} watches"

  attr :by, :map, required: true, doc: "name, path and instance, `RailList.list/2`'s"
  attr :class, :any, default: nil

  # Which agent started a pinned row (ontic.web.shell.req.thread_pins). It takes a line of its
  # own where the state leaves it no room. `Rail` lays its link over the name (`.o-row-by`),
  # since a link holds none.
  defp started_by(assigns) do
    ~H"""
    <span
      class={[
        "o-row-dot flex max-w-full min-w-0 flex-wrap items-center gap-x-1.5 gap-y-0.5 text-graphite",
        @class
      ]}
      data-by
    >
      <span class="max-w-full min-w-0 truncate" data-by-name>by {@by.name}</span>
      <.instance_tag :if={@by.instance} name={@by.instance} variant={:pill} whole />
    </span>
    """
  end

  # A thread the owner pinned (ontic.web.shell.req.thread_pins): the pin its menu's Pin
  # wears, in icon gray right after the name, and a word for screen readers.
  defp pin_mark(assigns) do
    ~H"""
    <span class="flex h-(--o-lh-meta) shrink-0 items-center self-start" data-pinned>
      <.icon name="hero-pin-mini" class="size-3.5 text-icon" />
      <span class="sr-only">Pinned</span>
    </span>
    """
  end

  attr :id, :string, required: true

  # A chat thread's reply the owner has not read: a small ink dot after the
  # name, which the name's weight backs, and words for screen readers.
  defp unread_dot(assigns) do
    ~H"""
    <span id={@id} class="flex shrink-0 items-center" data-unread>
      <span class="size-2 rounded-full bg-ink" aria-hidden="true"></span>
      <span class="sr-only">New reply</span>
    </span>
    """
  end

  @doc """
  Whether a thread row draws compact: in the desk rail (`size` 32), Idle or
  Off, with nothing waiting, also when its machine was last heard. Every other row keeps its
  full height, and /threads keeps it for touch.
  """
  @spec compact_row?(map(), 32 | 40) :: boolean()
  def compact_row?(row, 32),
    do:
      row[:presence] in [:idle, :off] and not waited?(row) and
        (row[:count] || 0) == 0 and row[:unread?] != true

  def compact_row?(_row, _size), do: false

  @doc """
  A small tag on the shelf, the rail's chips: canvas with a hairline, so
  it reads as the same chip by day and at night. The well tags elsewhere
  use sit a step from the shelf by day and far from it at night.
  """
  @spec shelf_tag() :: String.t()
  def shelf_tag, do: "shrink-0 bg-canvas! inset-ring inset-ring-line"

  @doc """
  One rail entry, a place, a project under Projects or a thread row
  (ontic.web.shell.req.current_state). `current` draws the 3 px leading
  ink bar (`current_bar(:nav)` in Controls) and ink text, and sets
  aria-current="page", which the bar reads, so exactly one rail entry
  carries both. `parent`, a place whose child is current, reads ink
  and bold with no bar. Every other entry reads ink-2, and only those take the
  hover tint, which never looks current. Each carries `data-state`:
  current, parent or rest. `size="thread"` lays out a thread row
  (`thread_row/1`), and `size="compact"` its one-line quiet form.
  """
  attr :id, :string, required: true
  attr :current, :boolean, default: false
  attr :parent, :boolean, default: false
  attr :size, :string, default: "place", values: ~w(place thread compact)
  attr :class, :any, default: nil
  attr :rest, :global, include: ~w(navigate patch href method)
  slot :inner_block, required: true

  def nav_row(assigns) do
    ~H"""
    <.link
      id={@id}
      aria-current={@current && "page"}
      data-state={nav_state(@current, @parent)}
      class={[
        "flex w-full items-center transition-colors duration-(--o-dur-fast)",
        current_bar(:nav),
        nav_size(@size),
        nav_tone(@size, @current, @parent),
        @class
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </.link>
    """
  end

  defp nav_state(true, _parent), do: "current"
  defp nav_state(false, true), do: "parent"
  defp nav_state(false, false), do: "rest"

  defp nav_size("place"),
    do: "min-h-8.5 gap-2.5 rounded-md px-2.5 text-body-sm font-medium"

  defp nav_size("thread"), do: "mt-1 min-h-(--o-row-lg) gap-3 rounded-lg px-2.5 py-2"
  defp nav_size("compact"), do: "mt-0.5 min-h-9 gap-3 rounded-lg px-2.5 py-1"

  defp nav_tone("place", true, _parent), do: "text-ink font-semibold"
  defp nav_tone(size, true, _parent) when size in ["thread", "compact"], do: "text-ink"
  defp nav_tone("place", false, true), do: "text-ink font-semibold hover:bg-hover"
  defp nav_tone("place", false, false), do: "text-ink-2 hover:bg-hover hover:text-ink"
  defp nav_tone("compact", false, _parent), do: "text-ink-2 hover:bg-hover hover:text-ink"
  defp nav_tone("thread", false, _parent), do: "text-ink hover:bg-hover"

  @doc """
  The quiet line a list shows while the domain focus hides part of it
  (`OnticWeb.DomainFocus`): "Showing work only." or a space's name in its
  place, how many of the other domain's `noun`s it hides when any, as one run of text, and Show all at
  the row's end, a bordered button that sets the focus back to All. The
  text wraps beside the button, never under it. Nothing renders under All.
  """
  attr :id, :string, required: true
  attr :focus, :any, required: true, doc: "an `OnticWeb.DomainFocus` focus"
  attr :hidden, :integer, default: 0
  attr :noun, :string, default: "item", doc: "what the list holds, singular: thread, worker"
  attr :class, :any, default: nil

  def focus_note(assigns) do
    ~H"""
    <div
      :if={@focus != :all}
      id={@id}
      data-focus={OnticWeb.DomainFocus.value(@focus)}
      class={["flex items-center justify-between gap-3 text-meta text-graphite", @class]}
    >
      <p class="min-w-0">
        Showing {focus_words(@focus)} only.
        <span :if={@hidden > 0} data-hidden={@hidden}>{hidden_words(@hidden, @focus, @noun)}</span>
      </p>
      <.button
        id={@id <> "-all"}
        type="button"
        size="xs"
        class="shrink-0"
        phx-click="set_domain_focus"
        phx-value-focus="all"
      >
        Show all
      </.button>
    </div>
    """
  end

  # "3 personal threads hidden." Under a space the hidden rows come from both
  # sides of the wall, so the line names no domain.
  defp hidden_words(n, focus, noun) do
    noun = if n == 1, do: noun, else: noun <> "s"

    case focus do
      {:space, _slug} -> "#{n} #{noun} hidden."
      focus -> "#{n} #{OnticWeb.DomainFocus.other(focus)} #{noun} hidden."
    end
  end

  # "work", "personal" or a space's name, as the line reads it.
  defp focus_words({:space, _slug} = focus), do: OnticWeb.DomainFocus.label(focus)
  defp focus_words(focus), do: Atom.to_string(focus)

  @doc """
  The one line under a list that has this machine's rows only: what it leaves out, and on which
  linked machines. With no such machine it draws nothing.
  """
  attr :id, :string, required: true
  attr :what, :string, required: true, doc: ~s(the rows, as a sentence starts: "Agents")
  attr :machines, :list, required: true, doc: "the names of the linked machines"
  attr :class, :string, default: nil
  slot :inner_block, doc: "a link to the page that has them"

  def not_listed(assigns) do
    ~H"""
    <p :if={@machines != []} id={@id} class={["text-meta text-graphite", @class]}>
      {@what} on {names(@machines)} are not listed here. {render_slot(@inner_block)}
    </p>
    """
  end

  @doc """
  The one line on a page whose settings are of this machine and not of a linked one, while
  machines are linked.
  """
  attr :id, :string, required: true

  def this_machine(assigns) do
    ~H"""
    <p :if={linked_machines() != []} id={@id} class="mb-4 text-meta text-graphite">
      This machine, {Ontic.Instances.name()}. Each linked machine has its own.
    </p>
    """
  end

  @doc "The names of the linked machines that are switched on, for `not_listed/1`."
  @spec linked_machines() :: [String.t()]
  def linked_machines, do: for(%{enabled: true, name: name} <- Ontic.Fleet.Store.list(), do: name)

  @doc "Machines in a sentence: \"annex, birch and cedar\"."
  @spec names([String.t()]) :: String.t()
  def names([one]), do: one

  def names(machines) do
    {most, [last]} = Enum.split(machines, -1)
    "#{Enum.join(most, ", ")} and #{last}"
  end

  @doc """
  What a read-only page about another of the owner's machines shows while
  that machine is out of reach (ontic.web.shell.req.federated_views): an
  Offline lamp, one line saying what cannot load and when to retry, Retry
  <machine> (`retry`, an event) and Diagnose. The page's head already
  tags the machine. It is calm: a hollow ring, no red, since nothing on
  this machine broke.
  """
  attr :id, :string, required: true
  attr :instance, :string, required: true
  attr :what, :string, required: true, doc: "what the page reads: a project's name, this session"
  attr :retry, :string, required: true
  attr :error, :string, default: nil

  def peer_unreachable(assigns) do
    ~H"""
    <section
      id={@id}
      data-instance={@instance}
      class="grid gap-3 rounded-obj border border-line bg-raised px-4 py-4"
    >
      <.lamp id={@id <> "-lamp"} kind="quiet" variant={:text}>Offline</.lamp>
      <p class="text-body-sm text-ink">
        Can't load {@what} while {@instance} is offline. Retry once it answers.
      </p>
      <div class="flex flex-wrap items-center gap-2">
        <.button id={@id <> "-retry"} type="button" size="sm" phx-click={@retry}>
          <.icon name="hero-arrow-path-mini" class="size-4" /> Retry {@instance}
        </.button>
        <.diagnose
          id={@id <> "-diagnose"}
          failure={
            %{
              what: "Reading #{@what} on #{@instance}",
              error: @error || "#{@instance} is out of reach.",
              host: @instance,
              modules: ["Ontic.Fleet.Remote", "Ontic.Fleet.Peer"]
            }
          }
        />
      </div>
    </section>
    """
  end

  @doc """
  A count in its own badge: orange (`tone` :turn) for what waits on
  the owner, a well (:quiet) for any other count after a label, such as a
  digest filter's.
  """
  attr :id, :string, default: nil
  attr :tone, :atom, default: :turn, values: [:turn, :quiet]
  attr :size, :atom, default: :md, values: [:sm, :md]
  slot :inner_block, required: true

  def badge(assigns) do
    ~H"""
    <span
      id={@id}
      data-tone={@tone}
      class={[
        "inline-grid shrink-0 place-items-center rounded-md text-caption leading-flat font-bold tabular-nums",
        if(@size == :sm, do: "h-4 min-w-4 px-1", else: "h-5 min-w-5 px-1.5"),
        if(@tone == :turn, do: "bg-turn text-on-turn", else: "bg-well text-ink")
      ]}
    >
      {render_slot(@inner_block)}
    </span>
    """
  end

  @doc "Ontic's mark on an ink tile."
  attr :size, :string, default: "md", values: ~w(md lg)

  def brand(assigns) do
    ~H"""
    <span
      aria-hidden="true"
      class={[
        "grid shrink-0 place-items-center bg-ink text-canvas",
        if(@size == "lg", do: "size-(--o-av-56) rounded-lg", else: "size-7.5 rounded-md")
      ]}
    >
      <svg
        viewBox="0 0 24 24"
        class={if(@size == "lg", do: "size-7", else: "size-5")}
        fill="none"
        stroke="currentColor"
        stroke-width="1.6"
        stroke-linecap="round"
        stroke-linejoin="round"
      >
        <circle cx="7" cy="7.5" r="3.2" />
        <path d="M17 3.8l3.4 3.4-3.4 3.4-3.4-3.4z" />
        <path d="M12 14.2l3.6 6.1H8.4z" />
        <path d="M9.6 9.6l2 4M15.1 9.3l-2 4.2M10.2 7.4h3.4" />
      </svg>
    </span>
    """
  end

  @doc """
  System, Light and Dark, on `segmented/1`: a well track with the lit
  choice in ink. A choice sets data-theme on the open page at once and
  stores it in the theme cookie (the ThemeSegment hook in app.js, which
  sets aria-checked); the lit choice follows html's data-theme through
  CSS, so it is right on first paint. Every open switch follows a pick, so
  two on one page (the rail's popover over /settings) never disagree.
  """
  attr :id, :string, default: "theme-segment"
  attr :class, :any, default: nil

  def theme_segment(assigns) do
    assigns =
      assign(assigns, :choices, [
        %{value: "system", label: "System", icon: "hero-computer-desktop-micro"},
        %{value: "light", label: "Light", icon: "hero-sun-micro"},
        %{value: "dark", label: "Dark", icon: "hero-moon-micro"}
      ])

    ~H"""
    <.segmented
      id={@id}
      label="Theme"
      options={@choices}
      lit_by={:theme}
      hook="ThemeSegment"
      size="sm"
      class={@class}
    />
    """
  end

  @doc """
  The phone tab bar, 760 px and below, from the places whose phone placement
  is :tab, then More. It is not rendered inside a thread, where the composer
  row carries navigation. A tab whose place remembers a child (Projects keeps
  the last project) carries data-remember and the RememberTab hook in app.js.
  The Threads tab carries the waiting count as a badge clear of its icon
  (ontic.web.shell.req.waiting_count), hidden at 0.
  """
  attr :nav_active, :any, required: true
  attr :waiting, :integer, default: 0

  def tabbar(assigns) do
    assigns = assign(assigns, tabs: Enum.filter(Nav.places(), &(&1.phone == :tab)))

    ~H"""
    <nav
      :if={not thread?(@nav_active)}
      id="tabbar"
      aria-label="Places"
      data-band="bottom"
      class="fixed inset-x-0 bottom-0 layer-header flex border-t border-line bg-glass px-safe-tabbar pt-1 pb-safe backdrop-blur-lg backdrop-saturate-150 desk:hidden"
    >
      <.tab_item
        :for={tab <- @tabs}
        navigate={tab.path}
        id={"tab-#{tab.key}"}
        icon={tab.icon}
        label={tab.label}
        current={tab_lit?(tab, @nav_active)}
        data-remember={tab[:remember]}
        phx-hook={tab[:remember] && "RememberTab"}
      >
        <:badge :if={tab.key == :threads and @waiting > 0}>
          <.badge id="tab-threads-count">{@waiting}</.badge>
        </:badge>
      </.tab_item>
      <.tab_item
        id="tab-more"
        icon="hero-ellipsis-horizontal"
        label="More"
        current={more_lit?(@tabs, @nav_active)}
        aria-haspopup="dialog"
        aria-controls="more-sheet"
        aria-expanded="false"
        phx-click={open_sheet("more-sheet") |> JS.push("show", target: "#more-preferences")}
      />
    </nav>
    """
  end

  @doc """
  A phone place (ontic.web.shell.req.current_state): a tab in the tab bar
  (`layout={:tab}`, the icon over its label) or an entry in the More sheet
  (`layout={:row}`). When `current` its icon sits in an ink pill with
  canvas on it and its label reads ink and bold, and it carries
  aria-current="page" and `data-state="current"`; the rest read graphite
  (a tab) or ink (a row) with the icon bare. With `navigate` or `href`
  it renders a link, otherwise a button. The `badge` slot sits clear of
  the icon's top right, inside the tab bar's top hairline, in a 2 px
  canvas ring that keeps the orange off the ink pill at night.

  `layout={:dock}` draws a desktop toolbar icon with a screen reader
  label (ontic.web.shell.req.places_dock). Its `note`, such as "2 running", draws as its number in
  a quiet badge and reads whole to a screen reader. `parent`, a place whose
  page under it is open, draws an ink icon without a pill.
  """
  attr :id, :string, required: true
  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :current, :boolean, default: false
  attr :parent, :boolean, default: false
  attr :layout, :atom, default: :tab, values: [:tab, :row, :dock]
  attr :note, :string, default: nil, doc: "a dock tile's count in words, number first"

  attr :rest, :global, include: ~w(navigate patch href method)

  slot :badge

  def tab_item(%{layout: :dock} = assigns) do
    ~H"""
    <.link
      id={@id}
      aria-current={@current && "page"}
      data-state={nav_state(@current, @parent)}
      class={[
        "relative grid size-(--o-control) place-items-center rounded-full",
        cond do
          @current -> "bg-ink text-canvas"
          @parent -> "text-ink hover:bg-hover"
          true -> "text-icon hover:bg-hover hover:text-ink"
        end
      ]}
      {@rest}
    >
      <.icon name={@icon} class="size-5" />
      <span class={["sr-only", @parent && "font-semibold"]}>{@label} {@note}</span>
      <span
        :if={@note}
        data-note
        class="absolute -bottom-1 -right-1.5 flex rounded-md ring-2 ring-shelf"
        aria-hidden="true"
      >
        <.badge tone={:quiet}>{@note |> String.split(" ") |> hd()}</.badge>
      </span>
    </.link>
    """
  end

  def tab_item(assigns) do
    assigns =
      assign(assigns,
        state: nav_state(assigns.current, assigns.parent),
        link?: assigns.rest[:navigate] || assigns.rest[:href] || assigns.rest[:patch],
        classes: [
          "cursor-pointer transition-colors duration-(--o-dur-fast)",
          tab_layout(assigns.layout),
          tab_tone(assigns.layout, assigns.current or assigns.parent)
        ]
      )

    ~H"""
    <.link
      :if={@link?}
      id={@id}
      aria-current={@current && "page"}
      data-state={@state}
      class={@classes}
      {@rest}
    >
      <.tab_body
        icon={@icon}
        label={@label}
        current={@current}
        parent={@parent}
        layout={@layout}
        badge={@badge}
      />
    </.link>
    <button
      :if={!@link?}
      id={@id}
      type="button"
      aria-current={@current && "page"}
      data-state={@state}
      class={@classes}
      {@rest}
    >
      <.tab_body
        icon={@icon}
        label={@label}
        current={@current}
        parent={@parent}
        layout={@layout}
        badge={@badge}
      />
    </button>
    """
  end

  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :current, :boolean, required: true
  attr :parent, :boolean, required: true
  attr :layout, :atom, required: true
  attr :badge, :list, required: true

  defp tab_body(assigns) do
    ~H"""
    <span class={[
      "relative grid shrink-0 place-items-center rounded-full transition-colors duration-(--o-dur-fast)",
      tab_icon(@layout),
      if(@current, do: "bg-ink text-canvas", else: @layout != :tab && "text-icon")
    ]}>
      <.icon name={@icon} class={tab_icon_size(@layout)} />
      <span :if={@badge != []} class="absolute top-0 left-9.5 flex rounded-md ring-2 ring-canvas">
        {render_slot(@badge)}
      </span>
    </span>
    <span class={["min-w-0", @layout == :row && "flex-1", (@current or @parent) && "font-semibold"]}>
      {@label}
    </span>
    """
  end

  defp tab_icon(:tab), do: "h-8 w-14"
  defp tab_icon(:row), do: "h-8 w-11"

  defp tab_icon_size(:tab), do: "size-6"
  defp tab_icon_size(:row), do: "size-5.5"

  defp tab_layout(:tab),
    do:
      "flex min-h-(--o-sp-14) flex-1 flex-col items-center justify-center gap-1 rounded-lg text-caption leading-caption font-semibold"

  # A row's label starts at its icon whether it renders as a link or a
  # button, which would otherwise center its text.
  defp tab_layout(:row),
    do: "flex min-h-13 items-center justify-start gap-2.5 rounded-lg px-1.5 text-start text-body"

  defp tab_tone(:tab, true), do: "text-ink"
  defp tab_tone(:tab, false), do: "text-graphite"
  defp tab_tone(:row, true), do: "text-ink"
  defp tab_tone(:row, false), do: "text-ink hover:bg-hover"

  defp thread?({:thread, _slug}), do: true
  defp thread?(_active), do: false

  defp tab_lit?(%{key: key}, key), do: true
  defp tab_lit?(%{key: key}, {key, _child}), do: true
  defp tab_lit?(_tab, _active), do: false

  # Home is no place in More, so nothing in the bar is lit there.
  defp more_lit?(_tabs, :home), do: false
  defp more_lit?(tabs, active), do: not Enum.any?(tabs, &tab_lit?(&1, active))

  @doc """
  The Threads button that starts the composer row inside a thread on the
  phone (ontic.web.threads.req.phone_nav): #composer-threads links to
  /threads, carries the waiting count as a badge clear of its icon, and its
  aria-label names the count.
  """
  attr :waiting, :integer, default: 0

  def composer_threads(assigns) do
    ~H"""
    <.link
      navigate="/threads"
      id="composer-threads"
      aria-label={composer_threads_label(@waiting)}
      class="relative grid size-(--o-hit) shrink-0 place-items-center rounded-round bg-well text-ink-2 transition-colors duration-(--o-dur-fast) hover:bg-hover hover:text-ink desk:hidden"
    >
      <.icon name="hero-chat-bubble-left-right" class="size-5.5" />
      <span :if={@waiting > 0} class="absolute -top-1.5 -left-1.5">
        <.badge id="composer-threads-count">{@waiting}</.badge>
      </span>
    </.link>
    """
  end

  @doc ~s(The aria-label of #composer-threads: "Threads, 3 waiting on you".)
  @spec composer_threads_label(non_neg_integer()) :: String.t()
  def composer_threads_label(0), do: "Threads, nothing waiting on you"
  def composer_threads_label(n), do: "Threads, #{n} waiting on you"

  @doc """
  The phone More sheet (ontic.web.shell.req.more_sheet): the two ways into
  Annotate page side by side and the domain focus (#more-domain-focus,
  `OnticWeb.DomainFocus`) held at the top, then a list
  that scrolls when the phone is short: every place whose phone placement is
  :more as #more-<key>, Settings last, then the same preferences the
  rail's popover holds (#more-preferences, which renders its controls once
  More first opens, so no page carries them at rest). Log out is at the end of Settings alone, where no
  thumb lands on it by accident. It is a
  `Surfaces.sheet/1` the browser holds (`desk={:none}`, so it never shows
  wider than 760 px): More opens it with `open_sheet/2`, picking an entry
  navigates and closes it, and Escape, a tap outside it or a drag down
  closes it, with focus back on More.
  """
  attr :nav_active, :any, required: true
  attr :current_path, :string, required: true
  attr :look_version, :integer, default: nil

  attr :chords, :list, default: nil

  def more_sheet(assigns) do
    assigns = assign(assigns, entries: Enum.filter(Nav.places(), &(&1.phone == :more)))

    ~H"""
    <.sheet
      id="more-sheet"
      desk={:none}
      trigger="#tab-more, #page-back"
      pad={false}
      class="max-h-11/12 px-2 pb-safe-sheet [&_#more-rings_a]:h-auto! [&_#more-rings_a]:w-auto! [&_#more-rings_a]:flex-col [&_#more-rings_a]:gap-0! [&_#more-rings_a]:px-2!"
      role="dialog"
      aria-label="More"
    >
      <%!-- A phone has no right click and no keys, so the ways into Annotate page come first.
           As wide as their words, and one below the other where both do not fit. --%>
      <div id="more-annotate" class="mx-3 flex shrink-0 flex-wrap gap-2 pb-3 *:grow *:px-2!">
        <.button
          id="more-snap"
          type="button"
          size="sm"
          phx-click={close_sheet("more-sheet") |> snap_page()}
        >
          <.icon name="hero-camera-mini" class="size-4 shrink-0" /> Annotate page
        </.button>
        <.button
          id="more-part"
          type="button"
          size="sm"
          phx-click={close_sheet("more-sheet") |> snap_page(:part)}
        >
          <.icon name="hero-cursor-arrow-rays-mini" class="size-4 shrink-0" /> Comment on a part
        </.button>
      </div>
      <%!-- The focus stays put and whole; on a short phone the list under it
           scrolls. --%>
      <div id="more-focus" phx-hook=".AccountLabels" class="mx-3 grid shrink-0 gap-1.5 pb-2">
        <p class="text-meta font-semibold text-graphite">Focus</p>
        <.live_component
          module={OnticWeb.DomainFocus}
          id="more-domain-focus"
          size="phone"
          class="[&_#more-domain-focus]:gap-1"
        />
      </div>
      <.live_component module={OnticWeb.UsageStrip} id="more-rings" placement={:more} />
      <script :type={Phoenix.LiveView.ColocatedHook} name=".AccountLabels">
        export default {
          mounted() {
            const rings = document.getElementById("more-rings")
            const label = () => {
              for (const link of rings.querySelectorAll("a[aria-label]")) {
                if (link.querySelector("[data-account]")) continue
                const account = document.createElement("span")
                account.dataset.account = ""
                account.className = "max-w-28 truncate text-caption"
                account.textContent = link.getAttribute("aria-label").split(", ")[0].split(" · ").pop()
                link.append(account)
              }
            }
            this.observer = new MutationObserver(label)
            this.observer.observe(rings, {childList: true, subtree: true})
            label()
          },
          destroyed() { this.observer.disconnect() }
        }
      </script>
      <div id="more-list" class="min-h-0 overflow-y-auto overscroll-contain border-t border-line pt-1">
        <nav class="grid gap-0.5" aria-label="More places">
          <.tab_item
            :for={place <- @entries}
            layout={:row}
            navigate={place.path}
            id={"more-#{place.key}"}
            icon={place.icon}
            label={place.label}
            current={
              @nav_active == place.key or (place.key == :settings and Nav.setting(@nav_active) != nil)
            }
            phx-click={close_sheet("more-sheet")}
          >
            <:badge :if={place.key == :settings}>
              <.live_component module={OnticWeb.UpdateDot} id="more-update" />
            </:badge>
          </.tab_item>
        </nav>
        <div class="mt-1 border-t border-line px-3 pt-3 pb-1">
          <.live_component
            module={Preferences}
            id="more-preferences"
            prefix="more-"
            look_version={@look_version}
            lazy
            on_alerts={close_sheet("more-sheet")}
          />
        </div>
      </div>
    </.sheet>
    <.palette_layers
      current_path={@current_path}
      nav_active={@nav_active}
      chords={@chords}
    />
    """
  end

  attr :current_path, :string, required: true
  attr :nav_active, :any, required: true

  attr :chords, :list, default: nil

  defp palette_layers(assigns) do
    assigns = assign(assigns, :chords, assigns.chords || Nav.static_chords())

    ~H"""
    <div
      id="shell-keys"
      phx-hook=".Keys"
      class="contents"
      data-chords={Jason.encode!(@chords ++ Enum.map(focus_chords(), &Map.take(&1, [:chord])))}
      data-open-palette={open_sheet("palette")}
      data-open-shortcuts={open_sheet("shortcuts")}
      data-ticket-pattern={OnticWeb.Markdown.ticket_pattern()}
    >
      <%!-- A thread's header holds three controls on the phone, so its Search
           sits in More (#thread-more-search). Home's header has one. --%>
      <%!-- In the browser's top layer, so no surface can cover it. .Overlay
           opens and closes the dialog with the sheet (Surfaces). --%>
      <dialog
        id="palette-top"
        data-top-layer="palette"
        phx-mounted={JS.ignore_attributes("open")}
        aria-label="Search Ontic"
        class="fixed inset-0 m-0 h-dvh max-h-none w-full max-w-none overflow-hidden bg-transparent p-0 text-ink backdrop:bg-transparent"
      >
        <.sheet
          id="palette"
          search={false}
          desk={:drawer}
          role="dialog"
          aria-label="Search Ontic"
          aria-modal="true"
          data-keys-dialog
          trigger="#page-search, #thread-more-search, [data-sheet-search]"
          focus="#palette-query"
          keep="#palette-ctx"
          pad={false}
          class="h-dvh max-h-dvh rounded-none! max-desk:pb-safe-sheet [&>[data-sheet-grab]]:hidden desk:inset-auto! desk:top-16! desk:left-(--o-palette-left)! desk:h-auto desk:max-h-3/4 desk:w-(--o-palette-width,var(--o-layout-dialog))! desk:rounded-xl! desk:border desk:border-line"
        >
          <.live_component
            module={PaletteComponents}
            id="palette-content"
            path={@current_path}
          />
        </.sheet>
        <div id="palette-context-layer" class="contents"></div>
      </dialog>
      <.live_component module={OnticWeb.BwQuickDrawer} id="bw-quick" />
      <.live_component module={OnticWeb.AlertsComponents} id="alerts" />
      <.sheet
        id="shortcuts"
        desk={:drawer}
        role="dialog"
        aria-labelledby="shortcuts-heading"
        aria-modal="true"
        data-keys-dialog
        focus="#shortcuts-close"
        class="overflow-auto [&_dl>div]:flex [&_dl>div]:justify-between [&_dl>div]:gap-4 [&_dl>div]:rounded-md [&_dl>div]:px-2 [&_dl>div]:py-0.5 [&_dd]:shrink-0 [&_dd]:whitespace-nowrap [&_kbd]:rounded [&_kbd]:bg-well [&_kbd]:px-1.5 [&_kbd]:text-meta [&_kbd]:text-ink-2 max-desk:max-h-5/6 desk:inset-auto! desk:top-16! desk:left-1/2! desk:max-h-3/4 desk:w-(--o-layout-pop)! desk:-translate-x-1/2 desk:rounded-xl desk:border desk:border-line"
      >
        <div class="flex items-center justify-between gap-3">
          <h2 id="shortcuts-heading" class="text-title font-semibold text-ink">Keyboard shortcuts</h2>
          <.icon_button
            id="shortcuts-close"
            label="Close shortcuts"
            icon="hero-x-mark"
            phx-click={close_sheet("shortcuts")}
          />
        </div>
        <section
          :for={{heading, shortcuts} <- shortcut_groups(@chords)}
          class="mb-2"
        >
          <h3 class="px-2 py-1 text-meta font-semibold text-graphite">{heading}</h3>
          <dl class="grid gap-0.5 text-body-sm">
            <div :for={{keys, label} <- shortcuts}>
              <dt>{label}</dt>
              <dd><kbd>{keys}</kbd></dd>
            </div>
          </dl>
        </section>
        <a
          id="shortcuts-default-look"
          href={@current_path <> "?look=default"}
          class="flex min-h-(--o-hit) items-center gap-2.5 rounded-lg border border-safe-ink bg-safe-canvas px-3 text-meta font-semibold text-safe-ink"
        >
          <.icon name="hero-swatch-mini" class="size-4" /> Open this page in the starting look
        </a>
      </.sheet>
      <.link :for={chord <- @chords} navigate={chord.path} data-chord={chord.chord} class="hidden">
        {chord.label}
      </.link>
      <.link
        id="shell-import-cli-link"
        navigate="/sessions?import=1"
        class="hidden"
      >
        Import CLI Session...
      </.link>
      <%!-- The focus chords step the domain focus through the Shell hook. --%>
      <button
        :for={chord <- focus_chords()}
        type="button"
        data-chord={chord.chord}
        phx-click="cycle_domain_focus"
        phx-value-step={chord.step}
        class="hidden"
      >
        {chord.label}
      </button>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Keys">
      import {workbenchRoom} from "@/js/workbench_room.js"
      const visible = el => el && el.getClientRects().length && !el.disabled
      const mac = () => /mac|iphone|ipad|ios/i.test(navigator.userAgentData?.platform || navigator.platform || "")
      const pick = (root, selector) => [...root.querySelectorAll(selector)].filter(visible)
      const overlay = ".o-sheet[data-state=open], [data-kind=menu][data-state=open]"
      const topDialog = layers => layers.findLast(el => el.matches("[data-keys-dialog]"))
      const editable = node => node?.isContentEditable || node?.matches?.("input, textarea, select")
      // The workbench stands open beside every thread, so there it is part of the page. Over the
      // text and in full screen it is a sheet like any other.
      const beside = el => el.id === "thread-workbench" && el.dataset.fullscreen !== "true" && workbenchRoom() !== "over"
      const historyBlocked = () => "picking" in document.documentElement.dataset ||
        [...document.querySelectorAll(overlay + ', dialog[open], [role=dialog]:not([data-state=closed], [hidden], [aria-hidden=true])')].some(el => !beside(el))
      // Cmd+[ and Cmd+] mean nothing in a plain text field and under a sheet, so they do there
      // what the buttons do. A rich editor indents with them, and a pick and a drawing stay.
      const historyTaken = path => "picking" in document.documentElement.dataset ||
        document.querySelector("#annotator[data-state=open]") || path.some(node => node?.isContentEditable)
      const panel = "#fact-panel, #evidence-drawer, #ticket-panel, #ticket-drawer"
      const focusedObject = "[id^='object-'], [data-att-object], [data-hold], .o-sheet, article"
      const waitingRows = "#waiting-index > li[id^='waiting-row-']:not([data-answered])"
      // What a can reach. A reversible or secondary control, or one the
      // server marks data-key-approve (a thumbs up that Undo reverses),
      // clicks; a call they can't undo takes focus, so Enter decides.
      const approve = [
        "[data-key-approve]", "[phx-click=att_signoff]:not([phx-value-as_is])", "[phx-click=att_approve]",
        "[phx-click=approve]", "[phx-click=allow_once]", "[phx-click=att_proposal]",
        "[phx-click=att_thumbs]", "[phx-click=att_remote][phx-value-decision=allow_once]",
        "[phx-click=att_remote][phx-value-decision=approve]:not([phx-value-as_is])",
        "[phx-click=att_remote][phx-value-decision=thumbs_up]"
      ].join(", ")

      export default {
        mounted() {
          this.el.addEventListener("ontic:tickets", () => this.toggleTickets())
          this.keydown = event => this.press(event)
          this.keyup = event => this.release(event)
          this.cmdJumpSlots = []
          this.clearCmdHeld = () => this.setCmdHeld(false)
          this.onVisibility = () => { if (document.hidden) this.setCmdHeld(false) }
          this.openImportCli = () => {
            const ev = new CustomEvent("ontic:open-import-cli", {cancelable: true})
            if (window.dispatchEvent(ev)) {
              const fallback = this.el.querySelector("#shell-import-cli-link")
              if (fallback) fallback.click()
              else window.location.assign("/sessions?import=1")
            }
          }
          this.menuHistory = event => {
            if (event.detail !== "back" && event.detail !== "forward") return
            event.preventDefault()
            this.navigateHistory(event, event.detail)
          }
          window.addEventListener("ontic:menu", this.menuHistory, true)
          const menu = window.webkit?.messageHandlers?.onticMenu
          if (menu) this.watchMenu(menu)
          this.flipTheme = () => {
            const mode = document.documentElement.dataset.theme
            const dark = mode === "dark" || (!mode && matchMedia("(prefers-color-scheme: dark)").matches)
            window.dispatchEvent(new CustomEvent("ontic:theme", {detail: {choice: dark ? "light" : "dark"}}))
          }
          // A tap or key that may settle a Waiting on you item notes the
          // rows' order, so att_settled can focus the row that took its place.
          this.noteRows = event => {
            if (event.target.closest?.("[phx-click^=att_]")) this.order = this.rowOrder()
          }
          window.addEventListener("keydown", this.keydown, true)
          window.addEventListener("keyup", this.keyup, true)
          window.addEventListener("blur", this.clearCmdHeld)
          window.addEventListener("phx:navigate", this.clearCmdHeld)
          document.addEventListener("visibilitychange", this.onVisibility)
          window.addEventListener("click", this.noteRows, true)
          this.el.addEventListener("ontic:flip-theme", this.flipTheme)
          this.el.addEventListener("ontic:import-cli-request", this.openImportCli)
          this.handleEvent("att_settled", ({id}) => requestAnimationFrame(() => this.settled(id)))
          // A key on a folded Waiting on you row opens it in place first;
          // once the Reveal hook has landed and focused its object, the
          // key acts on it.
          this.handleEvent("att_reveal", ({id}) => {
            const pending = this.pending
            if (!pending || id !== "object-" + pending.row) return
            this.pending = null
            requestAnimationFrame(() => requestAnimationFrame(() => requestAnimationFrame(() => {
              const object = document.getElementById(id)
              if (object) this.actOn(pending.key, object)
            })))
          })
        },
        destroyed() {
          this.setCmdHeld(false)
          this.stopMenu?.()
          window.removeEventListener("ontic:menu", this.menuHistory, true)
          window.removeEventListener("keydown", this.keydown, true)
          window.removeEventListener("keyup", this.keyup, true)
          window.removeEventListener("blur", this.clearCmdHeld)
          window.removeEventListener("phx:navigate", this.clearCmdHeld)
          document.removeEventListener("visibilitychange", this.onVisibility)
          window.removeEventListener("click", this.noteRows, true)
          this.el.removeEventListener("ontic:flip-theme", this.flipTheme)
          this.el.removeEventListener("ontic:import-cli-request", this.openImportCli)
        },
        visibleRailRows() {
          const scroll = document.getElementById("rail-scroll")
          if (!scroll) return []
          return pick(scroll, "[data-thread-row], a[id^='thread-row-'], a[id^='peer-thread-']")
        },
        setCmdHeld(on) {
          for (const slot of this.cmdJumpSlots) slot.removeAttribute("data-cmd-jump")
          this.cmdJumpSlots = []
          if (on) {
            document.documentElement.dataset.cmdHeld = "true"
            const prefix = mac() ? "⌘" : "^"
            const rows = this.visibleRailRows().slice(0, 9)
            rows.forEach((row, index) => {
              const slot = row.querySelector(".o-jump-slot")
              if (slot) {
                slot.dataset.cmdJump = prefix + (index + 1)
                this.cmdJumpSlots.push(slot)
              }
            })
          } else {
            delete document.documentElement.dataset.cmdHeld
          }
        },
        release(event) {
          const primary = mac() ? "Meta" : "Control"
          const held = mac() ? event.metaKey : event.ctrlKey
          if (event.key === primary || !held) this.setCmdHeld(false)
        },
        nextWaiting() {
          const waiting = pick(document, "#rail-scroll [data-presence=waiting]")
          if (!waiting.length) return false
          const current = waiting.findIndex(
            row => row.getAttribute("aria-current") === "page" || row.dataset.optimisticCurrent === "true"
          )
          const next = waiting[(current + 1) % waiting.length]
          return this.click(next)
        },
        watchMenu(menu) {
          // AppKit validates synchronously. Cache only changes to the effective commands.
          let previous
          // Focus moves inside one shadow tree never reach the window.
          const roots = []
          const listen = root => {
            root.addEventListener("focusin", report, true)
            root.addEventListener("focusout", blur, true)
            roots.push(root)
          }
          const trim = depth => {
            while (roots.length > depth) {
              const root = roots.pop()
              root.removeEventListener("focusin", report, true)
              root.removeEventListener("focusout", blur, true)
            }
          }
          const blur = event => {
            // Keep listening until the next focusin when focus moves within a root.
            if (!event.relatedTarget) report()
          }
          const report = () => {
            let focus = document.activeElement
            let depth = 1
            while (focus?.shadowRoot?.activeElement) {
              if (roots[depth] !== focus.shadowRoot) {
                trim(depth)
                listen(focus.shadowRoot)
              }
              depth++
              focus = focus.shadowRoot.activeElement
            }
            trim(depth)
            const typing = editable(focus)
            const navigate = !historyTaken([focus])
            const edit = !typing && document.querySelector("#annotator[data-state=open] [data-native-edit]")?.dataset.nativeEdit
            const state = {
              mounted: true,
              canBack: navigate && !!document.querySelector('[data-history=back]:enabled'),
              canForward: navigate && !!document.querySelector('[data-history=forward]:enabled'),
              ownsEdit: typeof edit === "string",
              canUndo: !!edit && edit.includes("undo"),
              canRedo: !!edit && edit.includes("redo"),
            }
            if (previous && Object.keys(state).every(key => previous[key] === state[key])) return
            previous = state
            menu.postMessage(state)
          }
          const restore = () => { previous = null; report() }
          const observer = new MutationObserver(report)
          observer.observe(document.documentElement, {
            subtree: true, childList: true,
            attributeFilter: ["data-state", "data-picking", "open", "hidden", "aria-hidden", "role",
              "contenteditable", "disabled", "data-native-edit"],
          })
          listen(window)
          window.addEventListener("pageshow", restore)
          this.stopMenu = () => {
            observer.disconnect()
            trim(0)
            window.removeEventListener("pageshow", restore)
            menu.postMessage({mounted: false})
          }
          report()
        },
        typing(event) {
          const path = event.composedPath?.() ?? [event.target]
          return path.some(editable)
        },
        navigateHistory(event, action) {
          // Alt and an arrow move by a word in a field, and a sheet keeps them.
          const taken = event.altKey ? this.typing(event) || historyBlocked()
            : historyTaken(event.composedPath?.() ?? [event.target])
          if (taken) return
          event.preventDefault()
          if (event.repeat) return
          const palette = document.getElementById("palette")
          if (palette?.dataset.state === "open") this.js().setAttribute(palette, "data-state", "closed")
          document.querySelector('[data-history="' + action + '"]')?.click()
        },
        press(event) {
          if (event.defaultPrevented || event.isComposing) return
          const target = event.target
          const key = event.key
          const lower = key.toLowerCase()
          const palette = document.getElementById("palette")
          const paletteOpen = palette?.dataset.state === "open"
          // While they pick a part of the page, every key is the picker's,
          // unless the palette is open over it.
          if ("picking" in document.documentElement.dataset && !paletteOpen) return
          const isMac = mac()
          const mod = isMac ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey
          if (key === (isMac ? "Meta" : "Control")) {
            if (!event.shiftKey && !event.altKey && !historyBlocked()) this.setCmdHeld(true)
            return
          }
          if (event.shiftKey || event.altKey || (isMac ? event.ctrlKey : event.metaKey)) {
            this.setCmdHeld(false)
          }
          // Cmd K is Surfaces' .Overlay's, which hears it before any surface.
          if (this.snapKey(event, key)) {
            this.setCmdHeld(false)
            event.preventDefault()
            if (paletteOpen) this.js().setAttribute(palette, "data-state", "closed")
            if (!event.repeat) window.dispatchEvent(new CustomEvent("ontic:snap"))
            return
          }
          if (this.sidebarKey(event, key)) {
            this.setCmdHeld(false)
            event.preventDefault()
            if (!event.repeat) window.dispatchEvent(new CustomEvent("ontic:toggle-sidebar"))
            return
          }
          if (this.ticketsKey(event, key) && !paletteOpen) {
            this.setCmdHeld(false)
            event.preventDefault()
            if (!event.repeat) this.toggleTickets()
            return
          }
          // Cmd+1..9 jump directly to the 1st..9th visible thread row in #rail-scroll.
          if (mod && !event.shiftKey && !event.altKey && key >= "1" && key <= "9") {
            const inApp = Boolean(window.webkit?.messageHandlers?.onticMenu)
            if ((inApp || !this.typing(event)) && !historyBlocked()) {
              const row = this.visibleRailRows()[Number(key) - 1]
              if (row) {
                event.preventDefault()
                this.setCmdHeld(false)
                if (!event.repeat) row.click()
                return
              }
            }
          }
          // Cmd+D puts the draft of the open thread aside or brings it back, from anywhere.
          if (mod && !event.shiftKey && !event.altKey && lower === "d" && !paletteOpen) {
            this.setCmdHeld(false)
            event.preventDefault()
            if (!event.repeat) document.getElementById("composer-input")?.dispatchEvent(new CustomEvent("ontic:toggle-draft"))
            return
          }
          // Power shortcuts (Cmd+Shift+D, Cmd+Shift+I, Cmd+Shift+M/E/A, Cmd+Alt+Down).
          if (mod && event.shiftKey && !event.altKey && lower === "d" && !paletteOpen && !document.getElementById("palette-ctx")) {
            this.setCmdHeld(false)
            event.preventDefault()
            if (!event.repeat) window.dispatchEvent(new CustomEvent("ontic:toggle-diff"))
            return
          }
          if (mod && event.shiftKey && !event.altKey && lower === "i" && !paletteOpen && !document.getElementById("palette-ctx")) {
            event.preventDefault()
            if (!event.repeat) window.dispatchEvent(new CustomEvent("ontic:toggle-inspector"))
            return
          }
          if (mod && event.shiftKey && !event.altKey && (lower === "m" || lower === "e" || lower === "a") && !paletteOpen && !document.getElementById("palette-ctx")) {
            const action = {m: "model", e: "effort", a: "permission"}[lower]
            event.preventDefault()
            if (!event.repeat) window.dispatchEvent(new CustomEvent("ontic:composer-action", {detail: {action}}))
            return
          }
          if (mod && event.altKey && !event.shiftKey && key === "ArrowDown" && !historyBlocked()) {
            event.preventDefault()
            if (!event.repeat) this.nextWaiting()
            return
          }

          if (!event.ctrlKey && !event.shiftKey && event.metaKey !== event.altKey && (isMac || event.altKey)) {
            const keys = event.metaKey ? ["[", "]"] : ["ArrowLeft", "ArrowRight"]
            const direction = keys.indexOf(key)
            if (direction >= 0) {
              this.setCmdHeld(false)
              this.navigateHistory(event, direction === 0 ? "back" : "forward")
              return
            }
          }
          if (event.metaKey || event.ctrlKey || event.altKey) return
          // Shift alone keeps a chord waiting for its capital, as g D.
          if (key === "Shift") return
          // The palette's menu runs its own keys, including Escape and Tab.
          if (document.getElementById("palette-ctx")) return
          switch (key) {
            case "Escape":
              this.chord = false
              this.bracketChord = false
              // Overlay has first refusal. Find also owns Escape in its field, and so does the
              // rail's project search while it is open.
              if (event.repeat || target.closest?.('[phx-keydown][phx-key="Escape"], [data-finding]')) return
              const expanded = '#entries [data-entry="you"] button[id$="-context-toggle"][aria-expanded="true"]'
              const annotation = target.closest?.(expanded) || pick(document, expanded).at(-1)
              // Select mode ends before anything stops.
              if (this.click(pick(document, "[data-select-done]")[0]) || this.click(annotation) || this.click(document.getElementById("composer-stop"))) event.preventDefault()
              return
            case "Tab":
              this.trap(event)
              return
          }

          if (paletteOpen && this.paletteKey(key, palette)) {
            event.preventDefault()
            return
          }
          if (this.typing(event)) {
            this.chord = false
            this.bracketChord = false
            return
          }
          if (key === "?") {
            this.chord = false
            this.bracketChord = false
            event.preventDefault()
            this.open(this.el.dataset.openShortcuts, document.getElementById("shortcuts"))
            return
          }
          // With the focus in the workbench its own keys count.
          if (pick(document, overlay).some(el => !el.matches(panel) && (!beside(el) || el.contains(target)))) return

          if (this.bracketChord) {
            this.bracketChord = false
            if (key === "w") {
              event.preventDefault()
              this.nextWaiting()
              return
            }
          }

          if (this.chord) {
            this.chord = false
            const chord = JSON.parse(this.el.dataset.chords).find(chord => chord.chord === key)
            if (chord) {
              event.preventDefault()
              this.el.querySelector(`[data-chord="${CSS.escape(chord.chord)}"]`).click()
              return
            }
          }

          const composer = document.getElementById("composer-input")
          switch (key) {
            case "g":
              this.chord = !event.repeat
              break
            case "]":
              this.chord = false
              this.bracketChord = !event.repeat
              break
            case "/":
              event.preventDefault()
              if (composer) composer.focus()
              else this.open(this.el.dataset.openPalette, palette)
              break
            case ".":
              if (this.click(document.getElementById("composer-stop"))) event.preventDefault()
              break
            case "j":
            case "k":
              if (this.focusRow(key === "j" ? 1 : -1)) event.preventDefault()
              break
            case "p": {
              const pin = document.getElementById("rail-pin-open")
              if (!pin || event.repeat) return
              event.preventDefault()
              pin.click()
              break
            }
            case "a":
            case "d":
            case "s":
            case "o":
              this.order = this.rowOrder()
              if (this.act(key, target)) event.preventDefault()
              break
          }
        },
        // Cmd+B on Apple keyboards, Ctrl+B elsewhere, so Ctrl+B in a Mac field still
        // moves the cursor back a letter.
        ticketsKey(event, key) {
          if (key.toLowerCase() !== "b" || event.shiftKey || event.altKey) return false
          return mac() ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey
        },
        // Cmd+S on Apple keyboards, Ctrl+S elsewhere, from a field too.
        sidebarKey(event, key) {
          if (key.toLowerCase() !== "s" || event.shiftKey || event.altKey) return false
          return mac() ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey
        },
        // Cmd+Shift+S on Apple keyboards, Ctrl+Shift+S elsewhere.
        snapKey(event, key) {
          if (key.toLowerCase() !== "s" || !event.shiftKey || event.altKey) return false
          return mac() ? event.metaKey && !event.ctrlKey : event.ctrlKey && !event.metaKey
        },
        toggleTickets() {
          const drawer = document.getElementById("bw-quick-drawer")
          if (drawer?.dataset.state === "open") this.pushEventTo("#bw-quick", "bwq-close", {})
          else this.pushEvent("open_bw_drawer", {refs: this.screenRefs()})
        },
        // The ticket ids they can see in #main: chips first, then ids in the
        // page's ref and in code, read with the reply renderer's pattern,
        // in the order they sit, at most 60.
        screenRefs() {
          const main = document.getElementById("main")
          if (!main) return []
          const box = main.getBoundingClientRect()
          const top = Math.max(box.top, 0)
          const bottom = Math.min(box.bottom, window.innerHeight)
          const inView = el => {
            const r = el.getBoundingClientRect()
            return r.width + r.height > 0 && r.bottom > top && r.top < bottom &&
              r.right > box.left && r.left < box.right
          }
          const refs = pick(main, "[data-ticket]").filter(inView).map(el => el.dataset.ticket)
          const pattern = new RegExp(this.el.dataset.ticketPattern, "g")
          for (const el of pick(main, "#page-ref, code").filter(inView)) {
            for (const match of el.textContent.matchAll(pattern)) refs.push(match[1])
          }
          return [...new Set(refs)].slice(0, 60)
        },
        open(command, layer) {
          if (layer.dataset.state !== "open") this.js().exec(command)
        },
        trap(event) {
          const dialog = pick(document, "#palette[data-state=open]")[0] || topDialog(pick(document, overlay))
          if (!dialog) return
          const items = pick(dialog, "a[href], button, input, select, textarea")
            .filter(el => el.tabIndex >= 0 && !el.disabled)
          const at = items.indexOf(document.activeElement)
          const end = event.shiftKey ? 0 : items.length - 1
          if (at === end || at < 0) {
            event.preventDefault()
            items[event.shiftKey ? items.length - 1 : 0]?.focus()
          }
        },
        paletteKey(key, palette) {
          if (!["ArrowDown", "ArrowUp", "Enter"].includes(key)) return false
          const query = palette.querySelector("#palette-query")
          if (key === "Enter" && document.activeElement !== query) return false
          const content = palette.querySelector("#palette-content")
          const rows = content?.paletteRows?.() || []
          if (!rows.length) return true
          const at = rows.findIndex(row => row.getAttribute("aria-selected") === "true")
          if (key === "Enter") {
            if (at >= 0) this.click(rows[at].querySelector("a, button"))
          } else {
            const next = key === "ArrowDown"
              ? (at + 1) % rows.length
              : (at <= 0 ? rows.length - 1 : at - 1)
            rows.forEach((row, index) => row.setAttribute("aria-selected", String(index === next)))
            query.setAttribute("aria-activedescendant", rows[next].id)
            rows[next].scrollIntoView({block: "nearest"})
            content.palettePreview()
          }
          return true
        },
        focusRow(step) {
          const candidates = "a[id^='thread-row-'], #nav-home, [phx-click=att_open], [data-row-toggle], a[data-map-node], #timeline a, a[id^='ticket-row-']"
          const active = document.activeElement
          const root = active.closest("#rail") || document.getElementById("main")
          let rows = pick(root, candidates)
          if (!rows.length) rows = pick(document, "#rail " + candidates.split(", ").join(", #rail "))
          if (!rows.length) return false
          const current = active.closest("#ticket-panel")
            ? rows.find(row => row.matches("a[id^='ticket-row-'][aria-current=true]"))
            : active
          const index = rows.indexOf(current)
          rows[index < 0 ? (step < 0 ? rows.length - 1 : 0) : (index + step + rows.length) % rows.length].focus()
          return true
        },
        act(key, target) {
          const open = "a[href], [phx-click=att_open], [id$='-open']"
          if (key === "o" && target.matches?.(open)) return this.click(target)
          const row = target.getAttribute?.("phx-value-row")
          const object = (row && document.querySelector("#" + CSS.escape("object-" + row))) || target.closest?.(focusedObject)
          if (object) return this.actOn(key, object)
          // A folded row opens in place, and the key waits for its object.
          const opener = row && target.matches?.("[phx-click=att_open]") && target
          if (!opener) return false
          this.pending = {key, row}
          return this.click(opener)
        },
        actOn(key, object) {
          if (key === "a") return this.approve(pick(object, approve))
          const selectors = {
            d: "[phx-click=att_deny], [phx-click=deny]",
            s: "[phx-click=att_settle]",
            o: "a[href], [phx-click=att_open], [id$='-open']"
          }
          return this.click(pick(object, selectors[key])[0])
        },
        // One safe control clicks. A call they can't undo, or a choice between
        // two (Add as work or personal), takes focus and waits for Enter.
        approve(controls) {
          const [first] = controls
          if (!first) return false
          const safe = first.hasAttribute("data-key-approve") ||
            ["reversible", "secondary"].includes(first.dataset.intent)
          if (safe && controls.length === 1) return this.click(first)
          first.focus()
          return true
        },
        rowOrder() {
          return pick(document, waitingRows).map(row => row.id)
        },
        // The settled row is gone; focus the row that moved into its place
        // unless focus already sits somewhere they put it.
        settled(id) {
          const at = (this.order || []).indexOf("waiting-row-" + id)
          this.order = null
          const active = document.activeElement
          if (at < 0 || (active && active !== document.body && active.isConnected)) return
          const rows = pick(document, waitingRows)
          rows[Math.min(at, rows.length - 1)]?.querySelector("[id^='waiting-row-'][id$='-open'], [data-row-toggle]")?.focus()
        },
        click(control) {
          if (!visible(control)) return false
          control.click()
          return true
        }
      }
    </script>
    """
  end

  # g d and g D step the domain focus; g 1 to g 7 jump to a tile of the
  # strip (OnticWeb.DomainFocus.order/0).
  defp focus_chords do
    [
      %{chord: "d", step: "next", label: "Next focus"},
      %{chord: "D", step: "prev", label: "Previous focus"}
    ] ++ for(n <- 1..7, do: %{chord: "#{n}", step: "#{n}", label: "Focus tile #{n}"})
  end

  defp shortcut_groups(chords) do
    [
      {"Go to", Enum.map(chords, &{"g " <> &1.chord, &1.label})},
      {"Focus",
       [
         {"g d", "Next focus"},
         {"g D", "Previous focus"},
         {"g 1 to g 7", "Jump to a focus in the strip"}
       ]},
      {"Here",
       [
         {"⌘ [ / ⌘ ]", "Back or forward"},
         {"⌘ 1 to ⌘ 9", "Jump to a thread in the rail"},
         {"⌘ K", "Search Ontic"},
         {"⌘ B", "Open tickets"},
         {"⌘ S", "Hide or show the sidebar"},
         {"⌘ D", "Put the draft aside or bring it back"},
         {"⌘ ⇧ D", "Toggle diff"},
         {"⌘ ⇧ I", "Toggle inspector"},
         {"⌘ ⇧ M / E / A", "Switch model, effort or permission"},
         {"⌘ ⌥ ↓ / ] w", "Next waiting thread"},
         {"⌘ ⇧ S", "Annotate page"},
         {"?", "Show shortcuts"},
         {"/", "Jump to the message field, or search"},
         {".", "Stop the turn"},
         {"j / k", "Move to the next or previous row"},
         {"p", "Pin or unpin the open thread"},
         {"a / d / s / o", "Approve, deny, settle or open the focused item"},
         {"a, Enter", "Approve on a call you can't undo needs Enter."},
         {"Esc", "Close what is open, or stop the turn"}
       ]}
    ]
  end

  @doc """
  Every page's frame (docs/design/STYLE.md, Placement): it centers the
  page at one of three widths, owns the side padding, the top offset and
  the gap under `page_head/1`, so every title sits on one baseline and
  every page starts its head and its content on one left edge.

    * `:read` (layout-narrow, 840 px) for settings and lists
    * `:work` (layout-page, 1200 px) for tickets and projects
    * `:wide` (layout-wide, 1240 px) for Look

  `class` adds the page's own layout (a grid, a flex column) and never
  its width or offsets. The page_frame rule of the controls lint refuses
  a page width set by hand in a LiveView. `side` puts a nav beside the page
  on the desk, inside the same frame (`settings_page/1`).
  """
  attr :width, :atom, default: :read, values: [:read, :work, :wide]

  attr :flush, :boolean,
    default: false,
    doc: "no bottom padding, for a page whose own bar ends it"

  attr :id, :string, default: nil
  attr :class, :any, default: nil
  attr :rest, :global
  slot :side
  slot :inner_block, required: true

  def page(%{side: [_ | _]} = assigns) do
    ~H"""
    <div
      id={@id}
      data-page={@width}
      class={[
        "mx-auto w-full px-4 pt-5 pb-10 desk:px-8 desk:pt-8 desk:pb-16",
        page_width(@width)
      ]}
      {@rest}
    >
      <div class="panel:flex panel:items-start panel:gap-10">
        {render_slot(@side)}
        <div data-page-body class={["min-w-0 flex-1 [&>#page-head]:mb-5", @class]}>
          {render_slot(@inner_block)}
        </div>
      </div>
    </div>
    """
  end

  def page(assigns) do
    ~H"""
    <div
      id={@id}
      data-page={@width}
      class={[
        "mx-auto w-full px-4 pt-5 desk:px-8 desk:pt-8 [&>#page-head]:mb-5",
        !@flush && "pb-10 desk:pb-16",
        page_width(@width),
        @class
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </div>
    """
  end

  defp page_width(:read), do: "max-w-(--o-layout-narrow)"
  defp page_width(:work), do: "max-w-(--o-layout-page)"
  defp page_width(:wide), do: "max-w-(--o-layout-wide)"

  @doc """
  The frame every page of Settings sits in (ontic.web.shell.req.settings_page):
  `page/1` at one width for all of them, with the side nav on its left, so
  moving between them moves nothing but the page. The nav lists
  `OnticWeb.Nav.settings/0`, each #settings-nav-<key>, with the open one
  (`active`, and the /instances `tab`) lit, and Log out under a hairline.
  Below the `panel` breakpoint there is no room beside the page: the nav
  steps aside, each page's crumb leads back to Settings, and /settings
  itself lists the pages (`settings_list/1`).
  """
  attr :id, :string, required: true
  attr :active, :any, required: true, doc: "the Shell hook's @nav_active"
  attr :tab, :string, default: nil
  attr :class, :any, default: nil
  slot :inner_block, required: true

  def settings_page(assigns) do
    assigns = assign(assigns, :open, Nav.setting(assigns.active, assigns.tab))

    ~H"""
    <.page id={@id} width={:work} class={["panel:[&_#crumbs]:hidden", @class]}>
      <:side>
        <nav
          id="settings-nav"
          aria-label="Settings pages"
          class="sticky top-8 hidden w-52 shrink-0 gap-0.5 panel:grid"
        >
          <p class="mb-1 px-2.5 text-meta font-semibold text-graphite">Settings</p>
          <.nav_row
            :for={page <- Nav.settings()}
            {if(@active == :instances and page.place == :instances,
              do: [patch: page.path],
              else: [navigate: page.path]
            )}
            id={"settings-nav-#{page.key}"}
            current={@open != nil and @open.key == page.key}
          >
            <.icon name={page.icon_mini} class="size-4.5 shrink-0 text-icon" />
            {page.label}
          </.nav_row>
          <div class="mt-2 border-t border-line pt-2">
            <.settings_logout id="settings-logout" />
          </div>
        </nav>
      </:side>
      {render_slot(@inner_block)}
    </.page>
    """
  end

  @doc "A card of a settings page, under the heading `title`."
  attr :id, :string, required: true
  attr :title, :string, required: true
  slot :help
  slot :inner_block, required: true

  def settings_section(assigns) do
    ~H"""
    <section
      aria-labelledby={@id}
      class="grid min-w-0 gap-4 border-line max-desk:border-b max-desk:pb-6 desk:rounded-xl desk:border desk:bg-raised desk:p-5"
    >
      <div class="grid gap-1">
        <h2 id={@id} class="text-lead font-semibold text-ink">{@title}</h2>
        <p :if={@help != []} class="text-meta text-graphite">{render_slot(@help)}</p>
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end

  @doc """
  Where the side nav has no room, /settings lists the other settings pages
  above Preferences, each with the id #settings-list-<key>.
  """
  def settings_list(assigns) do
    ~H"""
    <nav
      id="settings-list"
      aria-label="Settings pages"
      class="divide-y divide-line overflow-hidden rounded-xl border border-line bg-raised panel:hidden max-desk:overflow-visible max-desk:rounded-none max-desk:border-0 max-desk:bg-transparent"
    >
      <.link
        :for={page <- Nav.settings()}
        :if={page.key != :preferences}
        navigate={page.path}
        id={"settings-list-#{page.key}"}
        class="flex min-h-13 items-center gap-3 px-4 text-body text-ink hover:bg-hover max-desk:px-0"
      >
        <.icon name={page.icon} class="size-5.5 shrink-0 text-icon" />
        <span class="min-w-0 flex-1 truncate">{page.label}</span>
        <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-icon" />
      </.link>
    </nav>
    """
  end

  @doc "Log out at the end of the Settings side nav or the narrow Settings page."
  attr :id, :string, required: true

  def settings_logout(assigns) do
    ~H"""
    <.nav_row
      id={@id}
      href={~p"/logout"}
      method="delete"
      class="max-panel:min-h-(--o-hit) max-panel:gap-3 max-panel:px-4 max-desk:px-0"
    >
      <.icon
        name="hero-arrow-right-start-on-rectangle-mini"
        class="size-4.5 shrink-0 text-icon max-panel:size-5.5"
      />
      <span class="min-w-0 flex-1 truncate">Log out</span>
    </.nav_row>
    """
  end

  @doc """
  The page head: crumbs when the page sits under a place, the title with
  an optional ref muted after it (ids go last), an optional description
  and actions. `page/1` sets the gap under it. On the phone the crumbs and
  the title live in the page's bar (`page_bar/1`), the h1 stays for screen
  readers alone, and the description and actions start the page.

  A page's one add action goes in `bar`, an icon button the phone's bar
  shows before Search (docs/design/STYLE.md, Phone rows). A page that
  gives one keeps its `actions` on the desk, so no row of buttons stands
  above the content on the phone; whatever else the phone needs from
  them, the page draws at the end of its list. `object_title` shows a
  long title (a ticket's) in full on the phone too, at title size, since
  the bar cuts it.
  """
  attr :crumbs, :list, default: []
  attr :show_current_crumb, :boolean, default: true
  attr :title, :string, default: nil
  attr :ref, :string, default: nil, doc: "an id after the title, such as a worker's ticket ref"
  attr :back, :map, default: nil, doc: "the phone bar's Back, when the crumbs don't name it"
  attr :object_title, :boolean, default: false, doc: "shows the full title on the phone too"
  attr :desk_actions, :boolean, default: false, doc: "keeps the actions on the desk alone"
  slot :description
  slot :actions
  slot :bar, doc: "the page's one add action as an icon button in the phone's bar"

  def page_head(assigns) do
    assigns =
      assign(assigns,
        title: assigns.title || title(assigns.crumbs),
        phone_actions?: assigns.actions != [] and assigns.bar == [] and not assigns.desk_actions
      )

    ~H"""
    <.page_bar crumbs={@crumbs} title={@title} back={@back}>
      <:trailing>{render_slot(@bar)}</:trailing>
    </.page_bar>
    <header
      id="page-head"
      class={[
        "relative flex flex-col gap-4 desk:flex-row desk:items-end desk:justify-between",
        (@description == [] and !@phone_actions? and !@object_title) && "max-desk:absolute"
      ]}
    >
      <div class="min-w-0 max-desk:contents">
        <nav
          :if={length(@crumbs) > 1}
          id="crumbs"
          aria-label="Breadcrumb"
          class="mb-2 flex flex-wrap items-center gap-1.5 text-meta text-graphite max-desk:hidden"
        >
          <%= for {crumb, i} <- Enum.with_index(@crumbs),
                  @show_current_crumb || i < length(@crumbs) - 1 do %>
            <span :if={i > 0} aria-hidden="true">/</span>
            <%= cond do %>
              <% i == length(@crumbs) - 1 -> %>
                <span aria-current="page">{crumb.label}</span>
              <% !@show_current_crumb && i == length(@crumbs) - 2 -> %>
                <.button navigate={crumb.path} intent={:tertiary} size="xs" class="-ml-2.5">
                  <.icon name="hero-chevron-left" class="size-4" />
                  {crumb.label}
                </.button>
              <% true -> %>
                <.link navigate={crumb.path} class="font-semibold text-ink-2 hover:text-ink">
                  {crumb.label}
                </.link>
            <% end %>
          <% end %>
        </nav>
        <h1 class={[
          "text-large font-bold tracking-tight",
          if(@object_title,
            do: "max-desk:text-title max-desk:font-semibold max-desk:tracking-normal",
            else: "max-desk:sr-only"
          )
        ]}>
          {@title}{if(@ref, do: " ")}
          <span
            :if={@ref}
            id="page-ref"
            class="font-mono text-body-sm font-medium tracking-normal whitespace-nowrap text-graphite"
          >
            {@ref}
          </span>
        </h1>
        <p
          :if={@description != []}
          class="mt-2 max-w-(--o-measure) text-body text-graphite max-desk:mt-0"
        >
          {render_slot(@description)}
        </p>
      </div>
      <div
        :if={@actions != []}
        data-page-actions
        class={["flex shrink-0 flex-wrap gap-2", !@phone_actions? && "max-desk:hidden"]}
      >
        {render_slot(@actions)}
      </div>
    </header>
    """
  end

  @doc """
  The phone's page bar (docs/design/STYLE.md, Phone shell): one opaque 52 px
  row that sticks to the top of main, so the page slides under it, as a
  thread's header does. `pull` draws it out of `page/1`'s padding to main's
  edges; a page that puts it straight in main passes false. A tab root (Threads, Projects,
  Workers) shows its title large and no Back. Every other page leads with
  Back, named for where it goes and going there: the crumb above it, or More
  for a place the More sheet lists, which Back opens. Its title sits centered
  at body size. Search ends the row, after the page's own `trailing`
  controls. `back` (`%{label, path}`) names Back where the crumbs can't,
  as for a tab filtered to one project. The desk never shows it.
  """
  attr :crumbs, :list, default: []
  attr :title, :string, required: true
  attr :back, :map, default: nil
  attr :pull, :boolean, default: true, doc: "out of page/1's padding to main's edges"
  slot :trailing

  def page_bar(assigns) do
    assigns = assign(assigns, :back, assigns.back || bar_back(assigns.crumbs))

    ~H"""
    <div
      id="page-bar"
      data-band="top"
      data-root={to_string(@back == :root)}
      class={[
        "sticky top-0 layer-header flex h-13 items-center gap-1 border-b border-line bg-canvas px-2 desk:hidden",
        @pull && "-mx-4 -mt-5 mb-5"
      ]}
    >
      <p
        :if={@back == :root}
        aria-hidden="true"
        class="min-w-0 flex-1 truncate pl-2 text-title font-bold tracking-tight narrow:text-lead"
      >
        {@title}
      </p>
      <div :if={@back != :root} class="flex min-w-0 flex-1 basis-0">
        <.back_link back={@back} />
      </div>
      <p
        :if={@back != :root}
        aria-hidden="true"
        class="max-w-1/2 min-w-30 truncate text-center text-body font-semibold"
      >
        {@title}
      </p>
      <div class={[
        "flex shrink-0 items-center justify-end gap-2",
        @back != :root && "flex-1 basis-0"
      ]}>
        {render_slot(@trailing)}
        <.search_button id="page-search" />
      </div>
    </div>
    """
  end

  # A tab root has no Back. A page under a crumb goes back to it; a place
  # the More sheet lists goes back to More.
  defp bar_back([_, _ | _] = crumbs), do: Enum.at(crumbs, -2)

  defp bar_back([%{path: path}]) do
    if Enum.any?(Nav.places(), &(&1.phone == :tab and &1.path == path)), do: :root, else: :more
  end

  defp bar_back([]), do: :more

  attr :back, :any, required: true

  defp back_link(%{back: :more} = assigns) do
    ~H"""
    <button
      id="page-back"
      type="button"
      aria-haspopup="dialog"
      aria-controls="more-sheet"
      aria-expanded="false"
      phx-click={open_sheet("more-sheet") |> JS.push("show", target: "#more-preferences")}
      class={back_class()}
    >
      <.icon name="hero-chevron-left" class={back_icon()} />
      <span class={back_word("More")}>
        More
      </span>
    </button>
    """
  end

  defp back_link(assigns) do
    ~H"""
    <.link id="page-back" navigate={@back.path} class={back_class()}>
      <.icon name="hero-chevron-left" class={back_icon()} />
      <span class={back_word(@back.label)}>
        {@back.label}
      </span>
    </.link>
    """
  end

  # On a narrow phone a word with no room for a few letters wraps below the one line that
  # shows, so the chevron stands alone. A screen reader still says it.
  defp back_class,
    do:
      "-ml-1 flex min-h-(--o-hit) max-w-full min-w-0 cursor-pointer items-center gap-0.5 rounded-md pr-1.5 text-body font-semibold text-ink narrow:h-(--o-hit) narrow:flex-wrap narrow:content-start narrow:overflow-hidden"

  defp back_icon, do: "size-5 shrink-0 narrow:my-3"

  # A short word shows whole or not at all, a long one from three or four letters on.
  defp back_word(word),
    do: [
      "truncate",
      if(String.length(word) > 6, do: "narrow:min-w-14 narrow:flex-1", else: "narrow:shrink-0")
    ]

  @doc "The phone button that opens search in a page header."
  attr :id, :string, required: true
  attr :class, :any, default: nil

  def search_button(assigns) do
    ~H"""
    <.icon_button
      id={@id}
      label="Search"
      icon="hero-magnifying-glass"
      phx-click={open_sheet("palette")}
      aria-haspopup="dialog"
      aria-controls="palette"
      class={["desk:hidden", @class]}
    />
    """
  end

  defp title([]), do: nil
  defp title(crumbs), do: List.last(crumbs).label

  @doc "An author whose source supplies a display name without an Ontic identity."
  attr :name, :string, required: true

  def named_author(%{name: name} = assigns) do
    if name in [nil, ""] or Ontic.Identity.owner_name?(name),
      do: owner_author(assigns),
      else: other_author(assigns)
  end

  defp owner_author(%{name: name} = assigns) do
    assigns =
      if name in [nil, ""],
        do: assign(assigns, actor: nil, name: "Unknown author"),
        else: assign(assigns, :actor, :owner)

    ~H"""
    <.who actor={@actor} class="font-semibold text-ink">{@name}</.who>
    """
  end

  defp other_author(%{name: "system:" <> _} = assigns) do
    ~H"""
    <.who actor={@name} class="font-semibold text-ink">{@name}</.who>
    """
  end

  defp other_author(assigns) do
    initials =
      assigns.name
      |> String.split()
      |> Enum.take(2)
      |> Enum.map_join(&String.first/1)
      |> String.upcase()

    assigns = assign(assigns, :initials, initials)

    ~H"""
    <span class="inline-flex min-w-0 items-center gap-1.5 font-semibold text-ink" data-who="person">
      <span
        aria-hidden="true"
        class="grid size-(--o-av-20) shrink-0 place-items-center rounded-round bg-person text-caption font-bold text-ink"
      >
        {@initials}
      </span>
      <span class="wrap-anywhere">{@name}</span>
    </span>
    """
  end

  @doc """
  A status lamp, never a button: a glyph and words in the kind's color, each
  kind with its own glyph shape so it reads without color too
  (ontic.web.shell.req.lamps). `kind` is turn (it waits on the owner), live,
  stuck (broken), done or quiet.

  `variant` :pill sets them on a pill: turn fills orange for an object's
  "Your call", live, stuck and done sit on their washes, and quiet has no
  box at all, so it never reads as an outlined button beside one. :text
  drops the pill for the glyph and colored words alone (`size` meta or
  body): Changed and Conflict on fact rows and the fact panel, Conflict on
  Home's conflict object, the index's Your call and a worker's state.
  A turn lamp in text is an outlined turn-ink diamond, so the only filled
  orange on an item stays its call and its one action.
  """
  attr :kind, :string, default: "quiet", values: ~w(turn live stuck done quiet)
  attr :variant, :atom, default: :pill, values: [:pill, :text]
  attr :size, :string, default: "meta", values: ~w(meta body), doc: "a text lamp's type size"
  attr :id, :string, default: nil
  attr :class, :any, default: nil, doc: "layout only, such as a margin"
  attr :rest, :global
  slot :inner_block, required: true

  def lamp(assigns) do
    ~H"""
    <span
      id={@id}
      data-lamp={@kind}
      data-variant={@variant}
      class={[
        "inline-flex shrink-0 items-center gap-1.5 font-semibold whitespace-nowrap",
        lamp_class(@variant, @kind, @size),
        @class
      ]}
      {@rest}
    >
      <.icon :if={@kind == "done"} name="hero-check-micro" class="size-3.5 shrink-0" />
      <i :if={@kind != "done"} aria-hidden="true" class={["shrink-0", lamp_glyph(@variant, @kind)]}>
      </i>
      <b class="font-semibold">{render_slot(@inner_block)}</b>
    </span>
    """
  end

  defp lamp_class(:pill, "quiet", _size), do: "h-6 text-caption leading-flat text-graphite"

  defp lamp_class(:pill, kind, _size),
    do: ["h-6 rounded-sm pr-2.5 pl-2 text-caption leading-flat", lamp_fill(kind)]

  defp lamp_class(:text, kind, size),
    do: [if(size == "body", do: "text-body-sm", else: "text-meta"), lamp_ink(kind)]

  defp lamp_fill("turn"), do: "bg-turn text-on-turn shadow-glow-turn"
  defp lamp_fill("live"), do: "bg-live-wash text-live-ink"
  defp lamp_fill("stuck"), do: "bg-stuck-wash text-stuck-ink"
  defp lamp_fill("done"), do: "bg-well text-ink-2"

  defp lamp_ink("turn"), do: "text-turn-ink"
  defp lamp_ink("live"), do: "text-live-ink"
  defp lamp_ink("stuck"), do: "text-stuck-ink"
  defp lamp_ink("done"), do: "text-live-ink"
  defp lamp_ink("quiet"), do: "text-graphite"

  # A diamond waits on the owner (filled on the orange pill, outlined in
  # turn-ink as text), a dot is live or stuck, a hollow ring is quiet.
  defp lamp_glyph(:pill, "turn"), do: "size-1.75 rotate-45 rounded-2xs bg-current"
  defp lamp_glyph(:text, "turn"), do: "size-2 rotate-45 rounded-2xs border-[1.5px] border-current"
  defp lamp_glyph(_variant, "live"), do: "size-1.75 rounded-round bg-live shadow-glow-live"
  defp lamp_glyph(_variant, "stuck"), do: "size-1.75 rounded-round bg-stuck"
  defp lamp_glyph(_variant, "quiet"), do: "size-1.75 rounded-round border border-current"

  @doc """
  The reconnect banner in the shell's top stack, above main, on the safe
  tokens (ontic.web.shell.req.reconnect_banner): while it shows it pushes
  the page's sticky header down and never covers it. The Reconnect hook in
  app.js moves it through its states: lost, still reconnecting after 5
  seconds with Try now, and back with the time and Dismiss, gone after 12
  seconds. A fourth says that Ontic's database does not answer
  (`Ontic.Repo.Watch`), and a fifth that Ontic restarts (`OnticWeb.Restarting`).
  Both leave the same way.
  """
  def reconnect_banner(assigns) do
    assigns = assign(assigns, :instance, instance_name())

    ~H"""
    <div id="reconnect" phx-hook="Reconnect" phx-update="ignore">
      <div class="flex justify-center px-2">
        <div
          id="reconnect-banner"
          hidden
          data-state="lost"
          role="status"
          aria-live="polite"
          class="group my-2 flex max-w-(--o-layout-toast) items-center gap-3 rounded-lg bg-safe-ink py-1.5 pr-1.5 pl-3.5 text-meta leading-meta text-safe-canvas shadow-pop animate-toast-in"
        >
          <.spinner size="md" tone={:on_safe} class="group-data-[state=back]:hidden" />
          <.icon name="hero-check-mini" class="hidden size-4 shrink-0 group-data-[state=back]:block" />
          <span
            id="reconnect-lost"
            class="hidden py-1.5 group-data-[state=lost]:inline"
          >
            Connection lost. Reconnecting to {@instance}.
          </span>
          <span id="reconnect-still" class="hidden py-1.5 group-data-[state=still]:inline">
            Still reconnecting to {@instance}.
          </span>
          <span id="reconnect-database" class="hidden py-1.5 group-data-[state=database]:inline">
            The database on {@instance} does not answer. Nothing can be saved until it is back.
            <span id="reconnect-hand" data-hand hidden>
              Ontic could not bring it back, so it needs a hand.
            </span>
          </span>
          <span
            id="reconnect-restarting"
            class="hidden py-1.5 group-data-[state=restarting]:inline"
          >
            Ontic is restarting on {@instance}. Chats and workers stop now and go on after the start.
            <span id="reconnect-update" data-update hidden>
              A large database takes longer.
            </span>
          </span>
          <span id="reconnect-back" class="hidden py-1.5 group-data-[state=back]:inline">
            Reconnected at <span data-back-time></span>.
          </span>
          <button
            id="reconnect-try"
            type="button"
            data-reconnect="try"
            class={["hidden group-data-[state=still]:inline-flex", banner_button_class()]}
          >
            Try now
          </button>
          <button
            id="reconnect-dismiss"
            type="button"
            data-reconnect="dismiss"
            class={["hidden group-data-[state=back]:inline-flex", banner_button_class()]}
          >
            Dismiss
          </button>
        </div>
      </div>
    </div>
    """
  end

  defp banner_button_class do
    "min-h-(--o-control-sm) shrink-0 cursor-pointer items-center rounded-sm bg-safe-wash px-3 font-semibold whitespace-nowrap text-safe-canvas hover:bg-safe-wash-hover"
  end

  @doc """
  The way back to a dialog the palette led away from
  (ontic.web.shell.req.palette_comeback). assets/js/comeback.js shows it on
  every other page and opens the dialog again with what they had typed.
  """
  def comeback_bar(assigns) do
    ~H"""
    <div
      id="comeback"
      phx-hook="Comeback"
      phx-update="ignore"
      hidden
      class="border-b border-line bg-canvas px-2"
    >
      <div class="flex items-center justify-center gap-1">
        <.link
          id="comeback-go"
          navigate="/"
          class="flex min-h-(--o-hit) min-w-0 items-center gap-1 px-2 text-meta font-semibold text-ink"
        >
          <.icon name="hero-chevron-left-mini" class="size-4 shrink-0" />
          <span class="truncate">Back to <span data-comeback-label></span></span>
        </.link>
        <.icon_button id="comeback-close" label="Forget it" icon="hero-x-mark-mini" size="sm" />
      </div>
    </div>
    """
  end

  @doc """
  The banner a ?look=default page load shows in the shell's top stack, on
  the safe tokens, with a link to the same page without the flag
  (ontic.look.req.default_look_recovery). It pushes the page's sticky
  header down and never covers it.
  """
  attr :current_path, :string, required: true

  def default_look_banner(assigns) do
    ~H"""
    <div id="look-default" class="flex justify-center px-2">
      <div
        id="look-default-banner"
        role="status"
        class="my-2 flex max-w-(--o-layout-toast) items-center gap-3 rounded-lg bg-safe-ink py-1.5 pr-1.5 pl-4 text-meta leading-meta text-safe-canvas shadow-pop"
      >
        <span>This page is in the starting look. Other pages keep the latest one.</span>
        <a
          id="look-default-back"
          href={@current_path}
          class="inline-flex min-h-(--o-control-sm) shrink-0 items-center rounded-sm bg-safe-wash px-3 font-semibold whitespace-nowrap text-safe-canvas hover:bg-safe-wash-hover"
        >
          Back to the latest look
        </a>
      </div>
    </div>
    """
  end
end
