defmodule OnticWeb.ThreadComponents do
  @moduledoc """
  The parts of a thread (ontic.web.threads): the header with the harness
  picker and Session info, the entries (the owner's bubbles, the agent's
  messages rendered from markdown with citation chips, system lines, day
  dividers, the new marker, the files an agent showed with
  `thread.show_file`, and each finished turn's evidence row), the
  work row while a turn runs, the evidence drawer a row opens, the call
  detail, the run line the session reader shows (\`activity/1\`), the since
  card and the composer with its colocated hook.

  The composer's draft lives in the browser (assets/js/stored_drafts.js, keyed
  by thread) and is never sent to the server until Send; each draft carries a message
  id, so a repeated submit reaches the session once
  (ontic.web.threads.req.composer_keys_and_draft, req.message_once).
  """
  use OnticWeb, :live_component

  alias Ontic.Activity
  alias Ontic.Agents.Presence
  alias Ontic.Fleet.Copies.Archive
  alias Ontic.Fleet.Remote, as: Fleet
  alias Ontic.Harness.Models
  alias Ontic.Holds.About
  alias Ontic.Runtime.{Launch, Profiles}
  alias Ontic.Stamp
  alias Ontic.Threads.Asked

  alias OnticWeb.{
    CardLinks,
    Entities,
    EvidenceSource,
    FactComponents,
    Glyphs,
    LinkedPlace,
    Markdown,
    Nav,
    ObjectComponents,
    OwnWorkComponents,
    PageLinks,
    OutsideLinks,
    PullLinks,
    SessionComponents,
    ShellComponents,
    Wakes
  }

  alias OnticWeb.ThreadLive.{CouncilRoom, Entries, Thread}

  ## Header

  @doc "The way back from a helper's thread to the one that asked it, in the phone's header."
  attr :parent, :map, required: true, doc: "its `name` and `path`"

  def parent_back(assigns) do
    ~H"""
    <.link
      patch={@parent.path}
      id="thread-back"
      class="-ml-1 flex min-h-(--o-hit) max-w-1/3 shrink-0 items-center gap-0.5 rounded-md pr-1.5 text-body font-semibold text-ink desk:hidden"
    >
      <.icon name="hero-chevron-left" class="size-5 shrink-0" />
      <span class="truncate">{@parent.name}</span>
    </.link>
    """
  end

  @doc "Whose helper it is, in the desk's header, as a link to that thread."
  attr :parent, :map, required: true, doc: "its `name` and `path`"

  def parent_link(assigns) do
    ~H"""
    <.link
      id="thread-parent"
      patch={@parent.path}
      class="flex min-w-0 font-semibold text-ink-2 hover:text-ink hover:underline max-desk:hidden"
    >
      <span class="truncate">Helper of {@parent.name}</span>
    </.link>
    """
  end

  @doc """
  The thread header: on the phone the back link "Threads", or the parent
  agent's name on a helper's thread, which links back there on the desk
  as "Helper of <parent>" after the presence word; the agent's mark
  with its presence ring, its name (a worker's ticket title, its ref muted
  after) and its presence word, `#thread-state`, which Session info reads
  too (ontic.web.shell.req.presence_words); then where it runs as
  `<.runs_on>` tags for a thread with no quick switches in its composer
  (a worker, a helper): the harness alone on the phone, and on a
  desktop-width page the harness, model, profile and, for a worker, its
  permission. From the `panel` breakpoint the line also names the machine
  (`instance`) and the folder (`cwd`, as `folder/1`), which a narrower page
  reads in Session info.
  Usage rings, Inspector and More follow the title. More holds the Run free
  switch, Jump to a turn and Session info. The phone also keeps Jump to a
  turn in the composer dock.

  Edit agent (#thread-definition, ontic.web.threads.req.edit_agent_inline)
  is an icon button (adjustments) beside the agent's name it edits, never a
  text button across the header: after the title on an agent's own chat,
  and after the agent's name (#thread-agent) in the line under the title on
  a project or standalone thread, whose title names the thread instead.
  On phones, More holds Edit agent and Rename to leave room for the name.

  A project thread's header also draws a Rename button (a pencil) right
  after its title, which opens `#thread-rename-sheet` over the page, which
  the browser holds until Save sends the title, then its harness's mark, and its
  project as a muted link after the presence word. A standalone thread
  reads "New thread" until its first message names it.
  """
  attr :thread, :map, required: true
  attr :presence, :atom, required: true
  attr :mode, :atom, default: nil, doc: "the live session's mode, nil with none"
  attr :pairs, :list, default: []
  attr :profile_domains, :map, default: %{}
  attr :info_open, :boolean, default: false
  attr :find_open, :boolean, default: false, doc: "whether Find in this thread is open"

  attr :waiting, :integer,
    default: 0,
    doc: "what waits on them across threads, as the phone's back link counts it"

  attr :fresh, :boolean,
    default: false,
    doc:
      "no session has run yet, so a thread with a record leaves Off out of the line under its title, which starts with the agent's name"

  attr :instance, :string, default: nil, doc: "this machine's name"
  attr :cwd, :string, default: nil, doc: "the folder the thread works in, whole"

  attr :ledger, :map,
    default: %{waiting: 0, failed: 0},
    doc: "what waits and what failed in its Ledger (`Panel.ledger/1`)"

  attr :asks_open, :integer,
    default: 0,
    doc: "how many holds wait here, for the workbench's button"

  attr :workbench, :boolean, default: false, doc: "whether the workbench is open"
  attr :stands, :boolean, default: false, doc: "whether it has room beside the text"
  attr :inspector_tab, :string, default: nil
  attr :guard, :map, default: nil
  attr :autonomy_pill, :map, default: nil
  attr :home, :boolean, default: false, doc: "Home, whose phone header ends with Search"
  attr :chief, :map, default: nil, doc: "the chief of staff Home links to, nil without one"

  attr :operator, :string,
    default: nil,
    doc: "the Operator's address, which Home links to while the chief of staff here rests"

  def thread_header(assigns) do
    assigns =
      assign(assigns,
        state?: assigns.thread != nil and not quiet_start?(assigns),
        kept: assigns.thread && Archive.machine(Map.get(assigns.thread, :record)),
        wakes?: Wakes.line(assigns.guard) != nil
      )

    ~H"""
    <%!-- On the phone one opaque 52 px row that never changes height: Back,
         the mark, the name over its presence word, then Workbench, Ledger while something
         waits or failed there, and More, and on Home Search at the end, as every page's bar has it. The
         guard line and the autonomy pill live in Inspector Context there
         (docs/design/STYLE.md, Phone shell). --%>
    <header
      id="thread-header"
      class="@container flex min-h-(--o-row-lg) items-center border-b border-line bg-glass px-2 py-1 backdrop-blur-lg desk:flex-wrap desk:gap-x-2 desk:pr-4 desk:pl-14 phone-side:pl-4 max-desk:h-13 max-desk:min-h-0 max-desk:bg-canvas max-desk:py-0 max-desk:backdrop-blur-none"
    >
      <.link
        :if={!(@thread && @thread.parent)}
        navigate="/threads"
        id="thread-back"
        aria-label={ShellComponents.composer_threads_label(@waiting)}
        class="-ml-1 flex min-h-(--o-hit) min-w-(--o-hit) shrink-0 items-center gap-0.5 rounded-md pr-1.5 text-body font-semibold text-ink desk:hidden"
      >
        <.icon name="hero-chevron-left" class="size-5" /><span class="sr-only">Threads</span>
        <span :if={@waiting > 0} class="ml-1 inline-flex">
          <ShellComponents.badge id="thread-back-count">{@waiting}</ShellComponents.badge>
        </span>
      </.link>
      <%!-- A helper's thread goes back to its parent's, the way it came. --%>
      <.parent_back :if={@thread && @thread.parent} parent={@thread.parent} />
      <.agent_mark
        :if={@thread}
        id="thread-mark"
        mark={@thread.mark}
        size={32}
        presence={@presence}
        harness={mark_harness(@thread)}
        label={@thread.name}
      />
      <.icon :if={@home} name={Nav.place(:home).icon} class="size-6 shrink-0 text-icon max-desk:mr-2" />
      <div class="min-w-0 flex-1 desk:contents">
        <h1
          id="thread-title-line"
          class="flex min-w-0 items-center gap-1.5 text-body leading-body-sm font-semibold desk:flex-1"
        >
          <span
            id="thread-title"
            title={@thread && @thread.kind == :worker && @thread.name}
            class="truncate"
          >
            {cond do
              @thread -> Thread.title(@thread)
              @home -> Nav.place(:home).label
              true -> "Thread"
            end}
          </span>
          <%!-- A helper with no title goes by its model. --%>
          <.daybreak_mark :if={@thread && !@thread.helper_title} entry={@thread.runs} />
          <.edit_agent
            :if={@thread && @thread.kind == :chat && !@thread.record}
            thread={@thread}
            icon="hero-pencil-mini"
          />
          <.icon_button
            :if={@thread && @thread.record}
            id="thread-rename"
            class="max-desk:hidden @max-sm:hidden"
            icon="hero-pencil-mini"
            label="Rename thread"
            size="xs"
            aria-haspopup="dialog"
            aria-controls="thread-rename-sheet"
            phx-click={open_sheet("thread-rename-sheet")}
          />
          <span
            :if={@thread && @thread.ref && @thread.ref != @thread.name}
            id="thread-ref"
            title={@thread.ref}
            class="max-w-1/3 shrink-0 truncate font-mono text-caption font-medium text-graphite max-desk:hidden"
          >
            {@thread.ref}
          </span>
        </h1>
        <%!-- On the desk the subtitle uses the space under the header controls.
             Measure it against the thread column, which narrows beside Inspector. --%>
        <div
          :if={@thread}
          class="flex min-w-0 items-center gap-x-1.5 overflow-x-clip text-meta text-graphite desk:order-last desk:basis-full @3xl:desk:pl-10 @max-3xl:desk:gap-x-1 @max-3xl:desk:text-caption max-desk:overflow-hidden max-desk:text-caption"
        >
          <span :if={@kept} id="thread-kept" class="shrink-0">Archived</span>
          <.head_state
            :if={@state? && !@kept}
            presence={@presence}
            class="max-desk:shrink max-desk:truncate"
          />
          <span
            :if={(@state? || @kept) && (@thread.record || @thread.helper_title)}
            aria-hidden="true"
            class={(same_name?(@thread) or @kept) && "max-desk:hidden"}
          >
            ·
          </span>
          <span :if={@thread && @thread.helper_title} id="thread-helper-model" class="truncate">
            {@thread.name}
          </span>
          <.daybreak_mark :if={@thread && @thread.helper_title} entry={@thread.runs} />
          <span
            :if={@thread && @thread.record}
            class={[
              "flex min-w-0 items-center gap-0.5 desk:max-w-1/4 desk:shrink-0 panel:@max-3xl:max-w-1/5",
              @kept && "max-desk:hidden"
            ]}
          >
            <span
              :if={!same_name?(@thread)}
              id="thread-agent"
              title={@thread.name}
              class="truncate font-semibold text-ink-2"
            >
              {@thread.name}
            </span>
            <.edit_agent
              :if={@thread.agent.slug != "plain"}
              thread={@thread}
              label={
                if same_name?(@thread),
                  do: "Open #{@thread.agent.name}'s settings",
                  else: "Edit agent"
              }
            />
          </span>
          <span :if={@thread && @thread.parent} aria-hidden="true" class="max-desk:hidden">·</span>
          <.parent_link :if={@thread && @thread.parent} parent={@thread.parent} />
          <%!-- The phone's header has no room for the project: Threads goes back. --%>
          <span
            :if={@thread && @thread.record && @thread.project}
            aria-hidden="true"
            class="max-desk:hidden"
          >
            ·
          </span>
          <.link
            :if={@thread && @thread.record && @thread.project}
            id="thread-project"
            title={@thread.project.name}
            navigate={"/projects/" <> @thread.project.slug}
            class="flex min-w-0 max-w-1/4 shrink-0 items-center gap-1 text-graphite panel:@max-3xl:max-w-1/5 hover:text-ink hover:underline max-desk:hidden"
          >
            <Glyphs.kind_glyph kind={:project} class="size-3.5 shrink-0" />
            <span class="truncate">{@thread.project.name}</span>
          </.link>
          <span
            :if={@thread && @thread.record && @thread.record.archived_at && !@kept}
            aria-hidden="true"
          >
            ·
          </span>
          <span
            :if={@thread && @thread.record && @thread.record.archived_at && !@kept}
            id="thread-archived"
            class="shrink-0"
          >
            Archived
          </span>
          <span :if={!@kept && tuck_words(@thread)} aria-hidden="true" class="max-desk:hidden">
            ·
          </span>
          <ShellComponents.lamp
            :if={tuck = !@kept && tuck_words(@thread)}
            id="thread-tucked"
            kind={tuck_kind(@thread)}
            variant={:text}
          >
            {tuck}
          </ShellComponents.lamp>
          <span
            :if={@wakes?}
            data-pill-dot
            aria-hidden="true"
            class="max-desk:hidden panel:@max-3xl:hidden"
          >
            ·
          </span>
          <.guard_line guard={@guard} />
          <span
            :if={@autonomy_pill && @thread && !@kept && @thread.kind in [:chat, :helper]}
            data-pill-dot
            aria-hidden="true"
            class="max-desk:hidden panel:@max-3xl:hidden"
          >
            ·
          </span>
          <.autonomy_button
            :if={@autonomy_pill && @thread && !@kept && @thread.kind in [:chat, :helper]}
            pill={@autonomy_pill}
            open={@inspector_tab == "context"}
          />
          <%!-- The folder yields first when the column narrows. Session info
               carries the machine and the whole path at every width. --%>
          <span :if={@thread && @instance} aria-hidden="true" class="max-panel:hidden @max-3xl:hidden">
            ·
          </span>
          <.instance_tag
            :if={@thread && @instance}
            id="thread-machine"
            name={@kept || @instance}
            class={["shrink-0", !@kept && "max-panel:hidden"]}
          />
          <span :if={@kept} id="thread-retired" class="shrink-0">Retired</span>
          <span :if={@thread && @cwd} aria-hidden="true" class="@max-4xl:hidden max-panel:hidden">
            ·
          </span>
          <.folder
            :if={@thread && @cwd}
            id="thread-cwd"
            path={@cwd}
            class="@max-4xl:hidden max-panel:hidden"
          />
          <%!-- A thread with the composer's quick switches shows where it
               runs there, and a project thread's title carries its mark. --%>
          <.runs_on
            :if={@thread && @thread.runs && @pairs == [] && !@thread.parent && !@thread.record}
            id="thread-runs-phone"
            variant={:tags}
            harness={@thread.runs.harness}
            cut
            class="max-[22.5rem]:hidden desk:hidden"
          />
          <.runs_on
            :if={@thread && @thread.runs && @pairs == []}
            id="thread-runs"
            variant={:tags}
            harness={@thread.runs.harness}
            model={if @thread.kind != :helper, do: @thread.runs.model}
            profile={@thread.runs.profile}
            domain={@thread.runs.domain}
            permission={@thread.kind == :worker && (mode_pill(@mode) || @thread.runs[:permission])}
            class={[
              "relative whitespace-nowrap max-desk:hidden",
              if(@thread.runs.profile,
                do: "o-keep-domain o-keep-login",
                else: "o-drop-tags shrink-9999"
              )
            ]}
          />
        </div>
      </div>
      <.permission_toggle
        :if={@thread && permission?(@thread)}
        id="permission-switch"
        thread={@thread}
        mode={@mode}
        class="max-desk:hidden @max-sm:hidden desk:@max-lg:-mx-1"
        tight
      />
      <OnticWeb.ThreadPanel.toggle
        :if={@thread}
        count={@asks_open}
        open={@workbench}
        stands={@stands}
      />
      <.ledger_attention
        :if={@thread}
        waiting={@ledger.waiting}
        failed={@ledger.failed}
        class={@asks_open > 0 && @ledger.failed == 0 && "max-desk:hidden"}
      />
      <.icon_button
        :if={@thread && @thread.version}
        id="thread-info"
        icon="hero-information-circle"
        label="Session info"
        phx-click="info"
        aria-controls="session-info"
        expanded={@info_open}
        class="max-desk:hidden @max-md:hidden"
      />
      <.icon_button
        :if={@thread}
        id="thread-more-toggle"
        icon="hero-ellipsis-horizontal"
        label="More"
        expanded={false}
        aria-controls="thread-more"
        phx-click={open_sheet("thread-more")}
      />
      <.button
        :if={@home && @chief}
        id="home-ask-chief"
        patch={"/chat/" <> @chief.slug}
        intent={:secondary}
        size="sm"
        class="max-w-1/2 min-w-0 max-desk:shrink-0 max-desk:px-3"
      >
        <.icon name="hero-chat-bubble-left-mini" class="size-4 shrink-0" />
        <span class="truncate max-desk:sr-only">Ask {@chief.name}</span>
      </.button>
      <.button
        :if={@home && @operator}
        id="home-ask-operator"
        patch={@operator}
        intent={:secondary}
        size="sm"
        class="max-w-1/2 min-w-0 max-desk:shrink-0 max-desk:px-3"
      >
        <.icon name="hero-chat-bubble-left-mini" class="size-4 shrink-0" />
        <span class="truncate max-desk:sr-only">Ask Operator</span>
      </.button>
      <ShellComponents.search_button :if={@home} id="page-search" />
    </header>
    """
  end

  @settle_icons ~w(hero-check-circle-mini hero-arrow-uturn-left-mini)

  attr :thread, :map, required: true
  attr :linked, :string, default: nil, doc: "the page's path when the thread runs elsewhere"
  attr :artifacts, :boolean, default: false, doc: "a linked machine that answers its Artifacts"
  attr :open, :atom, default: nil, doc: "`:info` or `:artifacts` while that one is open"

  @doc """
  The thread's commands at the right edge of the desk (ontic.web.threads.req.edge_commands).
  They come out when the pointer rests at the edge or the grip takes focus. While the
  Inspector, a panel or Jump to a turn is open they stay, and that one stands to their left.
  Each presses its row in More, which keeps every command. The phone has More alone.
  """
  def thread_commands(assigns) do
    assigns = assign(assigns, :commands, edge_commands(assigns))

    ~H"""
    <div id="thread-commands" phx-hook=".ThreadCommands" class="o-commands max-desk:hidden">
      <button
        id="thread-commands-grip"
        type="button"
        data-control
        aria-label="Thread commands"
        aria-controls="thread-commands-strip"
        class="o-commands-grip layer-header"
      >
      </button>
      <div
        id="thread-commands-strip"
        role="group"
        aria-label="Thread commands"
        class="o-commands-strip grid gap-0.5 rounded-lg border border-line bg-raised p-1.5 shadow-pop"
      >
        <.icon_button
          :for={command <- @commands}
          id={"edge-" <> command.id}
          icon={command.icon}
          label={command.label}
          expanded={command[:expanded]}
          data-open={command[:expanded]}
          phx-click={command[:press] && JS.dispatch("click", to: "#" <> command.press)}
          data-copy={command[:copy]}
          data-copy-here={command[:copy] && true}
        >
          <:badge>
            <span aria-hidden="true" data-copy-label={command[:copy] && true} class="o-commands-tip">
              {command.label}
            </span>
          </:badge>
        </.icon_button>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ThreadCommands">
        // It opens for a pointer that rests at the edge, not for one that passes, drags the scroll
        // bar or stands on the header or the composer. ROOM is what the strip takes at the right
        // side while something stands beside it (--o-side-end). In a window with no room for both,
        // what opens has the side alone.
        const EDGE = 28, REST_MS = 160, LEAVE_MS = 350, ROOM = 76
        const root = document.documentElement
        export default {
          mounted() {
            this.strip = this.el.querySelector("#thread-commands-strip")
            this.grip = this.el.querySelector("#thread-commands-grip")
            this.wide = matchMedia("(min-width: 80rem)")
            this.listeners = new AbortController()
            const on = (target, name, act) => target.addEventListener(name, act, {signal: this.listeners.signal, passive: true})
            on(document, "pointermove", e => this.move(e))
            // Safari shows a focus that comes back after a click as one of the keyboard's, so the
            // last press says which it is. Only Tab moves a reader here: Shift alone or a shortcut
            // after a click on the grip says nothing. The capture hears it before a sheet stops it.
            window.addEventListener("keydown", e => { if (e.key === "Tab") this.keys = true }, {signal: this.listeners.signal, capture: true})
            on(document, "pointerdown", e => {
              this.keys = false
              this.calm()
              this.over = this.cover()
              if (this.out && !this.el.contains(e.target)) this.closeSoon()
            })
            // Not pointerleave: Safari styles the whole page again when one comes or goes on the root.
            on(root, "mouseleave", () => { this.calm(); this.closeSoon() })
            on(this.el, "focusin", () => { if (this.keyed()) this.show(true) })
            on(this.el, "focusout", () => this.closeSoon())
            on(this.grip, "click", () => { this.show(true); this.strip.querySelector("button").focus() })
            this.strip.addEventListener("click", e => this.uncover(e), {signal: this.listeners.signal, capture: true})
            on(this.wide, "change", () => this.sync())
            on(this.el, "keydown", e => {
              if (e.key !== "Escape" || e.defaultPrevented || !this.out || this.held) return
              e.stopPropagation()
              this.grip.focus({preventScroll: true})
              this.show(false)
            })
            // What takes the side: Jump to a turn marks the page, the Inspector marks
            // the thread, and the diff is a sheet of the page's overlays.
            this.thread = document.getElementById("thread")
            this.watch = new MutationObserver(() => this.sync())
            this.watch.observe(root, {attributes: true, attributeFilter: ["data-turn-index", "data-track", "data-room"]})
            this.watch.observe(this.thread, {attributes: true, attributeFilter: ["data-inspector-open"]})
            const overlays = document.getElementById("page-overlays")
            if (overlays) this.watch.observe(overlays, {childList: true, subtree: true})
            this.sync()
          },
          updated() { this.draw() },
          destroyed() {
            this.listeners.abort()
            this.watch.disconnect()
            this.calm()
            clearTimeout(this.leaving)
            root.style.removeProperty("--o-side-end")
          },
          taken() {
            return "turnIndex" in root.dataset || "inspectorOpen" in this.thread.dataset ||
              !!document.getElementById("diff-sheet")?.classList.contains("o-inspector")
          },
          // The list stands over the Inspector, which waits under it.
          cover() { return "turnIndex" in root.dataset },
          // The command of what is open closes it, and the command of what waits shows it again.
          // A press outside the list has closed it before the click, so what covered at the press counts.
          uncover(e) {
            const button = e.target.closest("button"), over = e.detail ? this.over : this.cover()
            if (!over || !button || !(button.id === "edge-turns" || "open" in button.dataset)) return
            e.stopPropagation()
            this.js().setAttribute(document.getElementById("turn-index"), "data-state", "closed")
          },
          sync() {
            // On the workbench's track the Inspector has the whole track.
            const track = root.dataset.track === "on" && root.dataset.room !== "over" && !this.cover()
            const taken = this.taken(), held = taken && this.wide.matches && !track
            this.gone = taken && !held
            if (held !== !!this.held) {
              this.held = held
              if (held) root.style.setProperty("--o-side-end", ROOM + "px")
              else root.style.removeProperty("--o-side-end")
              if (held) this.show(true)
              else this.closeSoon()
            }
            this.draw()
          },
          move(e) {
            if (e.pointerType !== "mouse") return
            const at = e.target
            const near = e.clientX >= innerWidth - EDGE && !e.buttons && at.closest?.("#main") && !at.closest("#thread-top, #composer-dock")
            if (near || (this.out && this.el.contains(at))) {
              clearTimeout(this.leaving)
              this.leaving = null
              if (!this.out) this.resting ||= setTimeout(() => this.show(true), REST_MS)
            } else {
              this.calm()
              if (this.out && !this.leaving) this.closeSoon()
            }
          },
          keyed() { return !!this.keys && this.el.contains(document.activeElement) },
          calm() {
            clearTimeout(this.resting)
            this.resting = null
          },
          closeSoon() {
            clearTimeout(this.leaving)
            this.leaving = setTimeout(() => {
              this.leaving = null
              if (!this.held && !this.keyed() && !this.strip.matches(":hover")) this.show(false)
            }, LEAVE_MS)
          },
          show(out) {
            this.calm()
            clearTimeout(this.leaving)
            this.leaving = null
            this.out = out
            this.draw()
          },
          draw() {
            this.el.toggleAttribute("data-out", !!this.out && !this.gone)
            this.el.toggleAttribute("data-gone", !!this.gone)
            const over = this.cover()
            for (const button of this.strip.querySelectorAll("[aria-expanded]")) {
              const open = String(button.id === "edge-turns" ? over === "turns" : !over && "open" in button.dataset)
              if (button.getAttribute("aria-expanded") !== open) button.setAttribute("aria-expanded", open)
            }
          },
        }
      </script>
    </div>
    """
  end

  # The commands of More that the edge offers, under the conditions More has for each.
  defp edge_commands(%{thread: thread, linked: linked} = assigns) do
    settle = thread |> tuck_items("thread-snooze") |> Enum.find(&(&1.icon in @settle_icons))

    Enum.filter(
      [
        %{
          id: "turns",
          press: "turn-index-toggle",
          icon: "hero-queue-list-mini",
          label: "Jump to a turn",
          expanded: false
        },
        Map.get(thread, :version) &&
          %{
            id: "find",
            press: "thread-find-toggle",
            icon: "hero-document-magnifying-glass-mini",
            label: "Find in this thread"
          },
        (assigns.artifacts || Map.get(thread, :agent)) &&
          %{
            id: "artifacts",
            press: "artifacts-toggle",
            icon: "hero-window-mini",
            label: "Artifacts",
            expanded: assigns.open == :artifacts
          },
        if(linked, do: Map.get(thread, :watch), else: thread.kind in [:chat, :worker]) &&
          %{
            id: "watch-pr",
            press: "thread-watch-pr",
            icon: "hero-code-bracket-square-mini",
            label: "Watch PR"
          },
        %{
          id: "copy-link",
          copy: linked || "/chat/" <> thread.slug,
          icon: "hero-link-mini",
          label: "Copy link"
        },
        %{
          id: "annotate",
          press: "thread-more-annotate",
          icon: "hero-camera-mini",
          label: "Annotate page"
        },
        settle && %{id: "settle", press: settle.id, icon: settle.icon, label: settle.label},
        (Map.get(thread, :version) || linked) &&
          %{
            id: "info",
            press: "more-thread-info",
            icon: "hero-information-circle",
            label: "Session info",
            expanded: assigns.open == :info
          }
      ],
      & &1
    )
  end

  @doc "When the thread wakes, in the header's line, which opens the Ledger. Nothing when nothing will."
  attr :guard, :map, required: true

  def guard_line(assigns) do
    assigns =
      assign(assigns, line: Wakes.line(assigns.guard), counts: Wakes.counts(assigns.guard))

    ~H"""
    <button
      :if={@line}
      id="thread-guard"
      type="button"
      phx-click="inspect_tab"
      phx-value-tab="ledger"
      title={@line <> " · " <> @counts}
      class="inline-flex min-w-0 cursor-pointer items-center gap-1 rounded-sm whitespace-nowrap text-ink-2 hover:text-ink hover:underline max-desk:hidden"
    >
      <.icon name={Ontic.Icons.of(:wakes)} class="size-3.5 shrink-0 text-icon" />
      <span class="min-w-0 truncate @max-lg:sr-only">
        {@line}<span class="@max-5xl:sr-only"> · {@counts}</span>
      </span>
      <span :if={@guard[:next_run_at]} class="sr-only">
        (<.clock id="thread-guard-countdown" until={@guard.next_run_at} />)
      </span>
    </button>
    """
  end

  @doc "How free the agent is (`ThreadGuard.autonomy_pill/2`), in the header's line. It opens Context."
  attr :pill, :map, required: true
  attr :open, :boolean, required: true

  def autonomy_button(assigns) do
    ~H"""
    <button
      id="thread-autonomy-pill"
      title={@pill.label}
      type="button"
      aria-expanded={to_string(@open)}
      aria-label={"Autonomy: #{@pill.label}. Open Context inspector"}
      phx-click="inspect_tab"
      phx-value-tab="context"
      class="inline-flex min-w-0 max-w-full cursor-pointer items-center gap-1 rounded-full bg-well px-2 py-0.5 text-caption font-medium text-ink-2 transition-colors duration-(--o-dur-fast) hover:bg-hover hover:text-ink max-desk:hidden"
    >
      <.icon
        name={
          if @pill.run_free?,
            do: "hero-bolt-micro",
            else: "hero-shield-check-micro"
        }
        class="size-3.5 shrink-0 text-icon"
      />
      <span class="truncate @max-lg:sr-only">{@pill.label}</span>
    </button>
    """
  end

  attr :thread, :map, required: true
  attr :mode, :atom, default: nil
  attr :info_open, :boolean, required: true
  attr :find_open, :boolean, required: true
  attr :diff_available, :boolean, required: true
  attr :artifacts, :boolean, default: false, doc: "a linked machine that answers its Artifacts"
  attr :preview, :map, default: nil

  attr :profiles, :list,
    default: [],
    doc:
      "the usage rings' profiles: on the phone the header has no room for the ring, so More holds it"

  attr :linked, :string,
    default: nil,
    doc:
      "the page's path when the thread runs on another machine, whose header holds some of these"

  attr :activity, :integer,
    default: nil,
    doc: "how much runs in its Activity, or nil where the thread has none"

  def thread_more(assigns) do
    assigns = assign(assigns, :pre, if(assigns.linked, do: "more-", else: ""))

    ~H"""
    <.sheet
      :if={@thread}
      id="thread-more"
      class="max-desk:max-h-sheet max-desk:overflow-y-auto max-desk:overscroll-contain"
      search={false}
      width={:panel}
      trigger="#thread-more-toggle"
      anchor="#thread-more-toggle"
      follow
      role="dialog"
      aria-label="More"
    >
      <div class="grid gap-1">
        <.button
          id="thread-more-search"
          intent={:tertiary}
          class="w-full justify-start! gap-2 desk:hidden"
          aria-haspopup="dialog"
          aria-controls="palette"
          phx-click={close_sheet("thread-more") |> open_sheet("palette")}
        >
          <.icon name="hero-magnifying-glass-mini" class="size-4" /> Search
        </.button>
        <OnticWeb.ThreadPanel.from_more />
        <.button
          :if={@activity}
          id="thread-more-activity"
          data-key-hint="inspector"
          data-key-label="Activity"
          intent={:tertiary}
          class="w-full justify-start! gap-2"
          phx-click={from_more("inspect_tab", %{tab: "evidence"})}
        >
          <.icon name="hero-view-columns-mini" class="size-4" /> Activity
          <span :if={@activity > 0} class="ml-auto text-graphite tabular-nums">
            {@activity}<span class="sr-only"> active</span>
          </span>
        </.button>
        <.thread_section thread={@thread} />
        <.button
          id="thread-more-annotate"
          intent={:tertiary}
          class="w-full justify-start! gap-2"
          phx-click={close_sheet("thread-more") |> snap_page()}
        >
          <.icon name="hero-camera-mini" class="size-4" /> Annotate page
        </.button>
        <OnticWeb.Inspector.smart_ring
          :if={@profiles != []}
          pre={@pre}
          profiles={@profiles}
          runs={@thread.runs}
          label="Usage"
          sheet="thread-more"
        />
        <.permission_toggle
          :if={@thread && permission?(@thread)}
          id="more-permission-switch"
          class="min-h-(--o-hit) w-full justify-between pl-10 pr-4"
          thread={@thread}
          mode={@mode}
        />
        <.button
          :if={@thread}
          intent={:tertiary}
          class="w-full justify-start! gap-2"
          id="turn-index-toggle"
          aria-label="Jump to a turn"
          aria-haspopup="dialog"
          aria-controls="turn-index"
          aria-expanded="false"
          phx-click={close_sheet("thread-more") |> open_sheet("turn-index")}
        >
          <.icon name="hero-queue-list-mini" class="size-4" /> Jump to a turn
        </.button>
        <.button
          :if={@thread && @thread.version}
          intent={:tertiary}
          class="w-full justify-start! gap-2"
          id="thread-find-toggle"
          aria-label="Find in this thread"
          phx-click={
            close_sheet("thread-more")
            |> JS.push(if(@find_open, do: "find_close", else: "find_open"))
          }
          aria-controls="thread-find"
          aria-expanded={to_string(@find_open)}
        >
          <.icon name="hero-document-magnifying-glass-mini" class="size-4" /> Find in this thread
        </.button>
        <.button
          id="thread-copy-link"
          intent={:tertiary}
          class="w-full justify-start! gap-2"
          data-copy={@linked || "/chat/" <> @thread.slug}
          data-copy-here
        >
          <.icon name="hero-link-mini" class="size-4" /> <span data-copy-label>Copy link</span>
        </.button>
        <.button
          id="thread-tickets"
          intent={:tertiary}
          class="w-full justify-start! gap-2 desk:hidden"
          phx-click={close_sheet("thread-more") |> JS.dispatch("ontic:tickets", to: "#shell-keys")}
        >
          <.icon name="hero-ticket-mini" class="size-4" /> Tickets on this screen
        </.button>
        <.button
          :if={@thread.record}
          id="thread-rename-phone"
          intent={:tertiary}
          class="w-full justify-start! gap-2"
          phx-click={close_sheet("thread-more") |> open_sheet("thread-rename-sheet")}
        >
          <.icon name="hero-pencil-mini" class="size-4" /> Rename thread
        </.button>
        <.button
          :if={@linked && @thread[:watch]}
          id="thread-watch-pr"
          intent={:tertiary}
          class="w-full justify-start! gap-2"
          aria-haspopup="dialog"
          phx-click={close_sheet("thread-more") |> JS.push("watch_pr")}
        >
          <.icon name="hero-code-bracket-square-mini" class="size-4" /> Watch PR
        </.button>
        <.button
          :if={@linked && @thread[:agent_name]}
          id="thread-definition-phone"
          intent={:tertiary}
          class={["w-full justify-start! gap-2", @thread.record && "desk:hidden"]}
          aria-haspopup="dialog"
          phx-click={close_sheet("thread-more") |> JS.push("edit_agent")}
        >
          <.icon name="hero-adjustments-horizontal-mini" class="size-4" /> Edit agent
        </.button>
        <.button
          :if={
            !@linked &&
              if(@thread.record, do: @thread.agent.slug != "plain", else: @thread.kind == :chat)
          }
          id="thread-definition-phone"
          navigate={"/agents/#{@thread.agent.slug}"}
          intent={:tertiary}
          class="w-full justify-start! gap-2 desk:hidden"
        >
          <.icon name="hero-adjustments-horizontal-mini" class="size-4" /> Edit agent
        </.button>
        <.button
          :if={@thread && !@linked && @thread.kind in [:chat, :worker]}
          id="thread-watch-pr"
          navigate={
            case OnticWeb.ThreadGuard.watch_target(@thread) do
              {:thread, id} -> "/prs?target=thread:" <> id
              {:agent, id} -> "/prs?target=agent:" <> id
              {:worker, ref} -> "/prs?target=worker:" <> ref
              _ -> "/prs"
            end
          }
          intent={:tertiary}
          class="w-full justify-start! gap-2"
        >
          <.icon name="hero-code-bracket-square-mini" class="size-4" /> Watch PR
        </.button>
        <.live_component
          :if={@diff_available}
          module={OnticWeb.DrawerToggle}
          id="diff-trigger"
          look={:button}
        />
        <.button
          :if={@preview && Map.get(@preview, :open?, true)}
          id="thread-more-preview"
          href={(@linked || "/chat/#{@thread.slug}") <> "/preview"}
          target="_blank"
          intent={:tertiary}
          class="w-full justify-start! gap-2"
        >
          <.icon name="hero-arrow-top-right-on-square-mini" class="size-4" /> Open preview
        </.button>
        <.button
          :if={@preview && @preview.running?}
          id="thread-preview-stop"
          intent={:tertiary}
          class="w-full justify-start! gap-2"
          phx-click={close_sheet("thread-more") |> JS.push("preview_stop")}
        >
          <.icon name="hero-stop-circle-mini" class="size-4" /> Stop preview
        </.button>
        <.live_component
          :if={@artifacts || (@thread && @thread.agent)}
          module={OnticWeb.DrawerToggle}
          id="artifacts-trigger"
          more={true}
          look={:button}
          class="w-full justify-start gap-2"
        />
        <.button
          :if={may_lead?(@thread)}
          id={@pre <> "thread-lead"}
          intent={:tertiary}
          class="w-full justify-start! gap-2"
          phx-click={close_sheet("thread-more") |> JS.push("thread_lead")}
        >
          <.icon name="hero-flag-mini" class="size-4" /> Make this thread the PM
        </.button>
        <.button
          :if={@thread && (@thread.version || @linked)}
          intent={:tertiary}
          class="w-full justify-start! gap-2"
          id="more-thread-info"
          data-control
          aria-label="Session info"
          phx-click={close_sheet("thread-more") |> JS.push("info")}
          aria-controls="session-info"
          aria-expanded={to_string(@info_open)}
        >
          <.icon name="hero-information-circle" class="size-4" /> Session info
        </.button>
      </div>
    </.sheet>
    """
  end

  attr :thread, :map, required: true

  # Settle, Snooze and Archive near the top of More (ontic.web.threads.req.thread_section),
  # the same actions a right click in the thread opens.
  defp thread_section(assigns) do
    {times, acts} =
      assigns.thread |> tuck_items("thread-snooze", &from_more/2) |> Enum.split_with(& &1[:until])

    assigns = assign(assigns, tuck: tuck(assigns.thread), times: times, acts: acts)

    ~H"""
    <div
      :if={@tuck}
      id="thread-section"
      role="group"
      aria-label="Thread"
      class="grid gap-1 border-b border-line pb-1"
    >
      <.section_row :for={item <- @acts} :if={item[:group] != :danger} item={item} />
      <.tuck_menu tuck={@tuck} times={@times} />
      <.section_row :for={item <- @acts} :if={item[:group] == :danger} item={item} />
    </div>
    """
  end

  # On the phone More steps back over its history entry first, or it would undo the way Home.
  defp from_more(event, value), do: "thread-more" |> close_sheet() |> after_close(event, value)

  attr :item, :map, required: true

  defp section_row(assigns) do
    ~H"""
    <.button
      id={@item.id}
      intent={:tertiary}
      class="w-full justify-start! gap-2"
      phx-click={@item.on_pick}
    >
      <.icon name={@item.icon} class="size-4" /> {@item.label}
    </.button>
    """
  end

  attr :thread, :map, required: true

  def thread_sheets(assigns) do
    ~H"""
    <%!-- Opened from More and from the page's right-click menu, both closed by then. --%>
    <.snooze_sheet :if={tuck(@thread)} id="thread-snooze" anchor="#thread-more-toggle" />
    <%!-- Rename opens over the page, so the header never moves. Save sends
         the title and description; Suggest a name asks Ontic's own model;
         Cancel, Escape or a tap outside closes it. --%>
    <.sheet
      :if={@thread && @thread.record}
      id="thread-rename-sheet"
      trigger="#thread-rename, #thread-more-toggle"
      anchor="#thread-rename, #thread-more-toggle"
      follow
      align={:start}
      focus="#thread-title-input"
      role="dialog"
      aria-label="Rename thread"
    >
      <.form
        for={%{}}
        id="thread-title-form"
        phx-submit={JS.push("rename_thread") |> close_sheet("thread-rename-sheet")}
        class="grid gap-3"
      >
        <.input
          id="thread-title-input"
          name="title"
          label="Thread title"
          value={@thread.record.title}
          placeholder={(@thread.agent || @thread).name}
          autocomplete="off"
        />
        <.input
          id="thread-description-input"
          name="description"
          type="textarea"
          rows="2"
          label="Description"
          value={@thread.record.description}
          placeholder="What this thread is about"
          maxlength={Ontic.Threads.Thread.description_max()}
        />
        <div class="flex flex-wrap items-center gap-2">
          <.button
            id="thread-suggest-name"
            type="button"
            intent={:tertiary}
            size="sm"
            class="mr-auto"
            phx-click={
              JS.push("shell_suggest_name", value: %{id: @thread.record.id})
              |> close_sheet("thread-rename-sheet")
            }
          >
            <.icon name="hero-light-bulb-mini" class="size-4" /> Suggest a name
          </.button>
          <.button
            id="thread-title-cancel"
            type="button"
            intent={:tertiary}
            size="sm"
            phx-click={close_sheet("thread-rename-sheet")}
          >
            Cancel
          </.button>
          <.button id="thread-title-save" type="submit" size="sm">Save</.button>
        </div>
      </.form>
    </.sheet>
    """
  end

  @doc "Whether the owner can make `thread` its project's lead (ontic.agents.lead_chat): an open project thread that is not yet."
  @spec may_lead?(map() | nil) :: boolean()
  # Another machine says so itself.
  def may_lead?(%{may_lead: may?}), do: may?

  def may_lead?(%{record: %{id: id, project_id: pid, archived_at: nil}, project: %{} = project})
      when is_binary(pid),
      do: project.lead_thread_id != id

  def may_lead?(_thread), do: false

  @doc """
  What Settle and Snooze act on: the open thread's record, or the agent of a chat that has
  its own row on the left rail (`Ontic.Agents.tuckable?/1`). nil for a thread that never
  leaves the lists. A linked machine's page brings its chat as `tuck`.
  """
  @spec tuck(map() | nil) :: map() | nil
  def tuck(%{record: %{archived_at: nil} = record}), do: record
  def tuck(%{record: %{}}), do: nil
  def tuck(%{tuck: chat}), do: chat

  def tuck(%{kind: :chat, agent: %Ontic.Agents.Agent{} = agent}),
    do: if(Ontic.Agents.tuckable?(agent), do: agent)

  def tuck(_thread), do: nil

  @doc """
  The actions that put the open thread away (ontic.web.threads.req.thread_section), only
  those valid now, in the words and the order of its row's menu on the left rail: Pin to top
  or Unpin, Settle or
  Bring back, Wake, Snooze until and Archive. Their ids start with `id`, and `send` makes
  the command that sends an event with its values.
  """
  @spec tuck_items(map() | nil, String.t(), (String.t(), map() -> JS.t())) :: [map()]
  def tuck_items(thread, id, send \\ &push/2) do
    case tuck(thread) do
      nil ->
        []

      tuck ->
        tuck_acts(tuck, id, send) ++ archive_item(thread, id, send)
    end
  end

  defp tuck_acts(tuck, id, send),
    do:
      [pin_item(tuck, id, send), state_item(tuck, id, send)] ++
        wake_item(tuck, id, send) ++ times(id, send)

  defp push(event, value), do: JS.push(event, value: value)

  defp pin_item(tuck, id, send) do
    {act, label} = if tuck.pinned_at, do: {"unpin", "Unpin"}, else: {"pin", "Pin to top"}

    %{
      id: "#{id}-#{act}",
      icon: Ontic.Icons.of(if(tuck.pinned_at, do: :unpin, else: :pin), :mini),
      label: label,
      on_pick: send.("thread_#{act}", %{})
    }
  end

  defp state_item(tuck, id, send) do
    if settled?(tuck),
      do: %{
        id: id <> "-unsettle",
        icon: "hero-arrow-uturn-left-mini",
        label: "Bring thread back",
        on_pick: send.("thread_unsettle", %{})
      },
      else: %{
        id: id <> "-settle",
        icon: "hero-check-circle-mini",
        label: "Settle thread",
        on_pick: send.("thread_settle", %{})
      }
  end

  defp wake_item(tuck, id, send) do
    for true <- [snoozed?(tuck)],
        do: %{
          id: id <> "-wake",
          icon: Ontic.Icons.of(:wake_now, :mini),
          label: "Wake thread now",
          on_pick: send.("thread_wake", %{})
        }
  end

  defp times(id, send) do
    [
      %{
        id: id <> "-hour",
        icon: Ontic.Icons.of(:time, :mini),
        label: "In 1 hour",
        heading: "Snooze until",
        on_pick: send.("thread_snooze", %{pick: "hour"})
      },
      %{
        id: id <> "-tomorrow",
        icon: "hero-sun-mini",
        label: "Tomorrow at #{Stamp.wall("09:00")}",
        on_pick: send.("thread_snooze", %{pick: "tomorrow"})
      },
      %{
        id: id <> "-monday",
        icon: "hero-calendar-mini",
        label: "Next Monday at #{Stamp.wall("09:00")}",
        on_pick: send.("thread_snooze", %{pick: "monday"})
      },
      %{
        id: id <> "-custom",
        icon: "hero-calendar-days-mini",
        label: "Pick a time",
        on_pick: "thread-more" |> close_sheet() |> open_sheet("thread-snooze-sheet")
      }
    ]
    |> Enum.map(&Map.put(&1, :until, true))
  end

  # An agent's own chat has no Archive.
  defp archive_item(%{record: %{}}, id, send),
    do: [
      %{
        id: id <> "-archive",
        icon: "hero-archive-box-mini",
        label: "Archive thread",
        group: :danger,
        on_pick: send.("archive_thread", %{})
      }
    ]

  defp archive_item(_chat, _id, _send), do: []

  # Snooze (ontic.web.threads.req.settle_snooze) as one menu: a row of More, whose section
  # holds Settle and Wake beside it, and without `times` all of them in Session info. A pick
  # sends its event; Pick a time opens the sheet with a date and time field.
  attr :id, :string, default: "thread-snooze"
  attr :tuck, :map, required: true
  attr :times, :list, default: nil, doc: "the row's times; none for Session info on the phone"
  attr :class, :any, default: nil

  def tuck_menu(%{times: nil} = assigns) do
    snoozed? = snoozed?(assigns.tuck)
    settled? = settled?(assigns.tuck)

    assigns =
      assign(assigns,
        icon: tuck_icon(settled?, snoozed?),
        label: tuck_label(settled?, snoozed?),
        words: state_words(assigns.tuck) || "Snooze or settle",
        items:
          for item <- tuck_acts(assigns.tuck, assigns.id, &push/2) do
            if item.id == assigns.id <> "-custom",
              do: %{item | on_pick: open_sheet(assigns.id <> "-sheet")},
              else: item
          end
      )

    ~H"""
    <div class={@class}>
      <.menu id={@id} label="Snooze or settle this thread" up>
        <:trigger
          label={@label}
          class="flex h-(--o-hit) w-full min-w-0 items-center gap-2 rounded-md border border-edge bg-raised px-3 text-body-sm font-semibold text-ink transition-colors duration-(--o-dur-fast) hover:bg-hover aria-expanded:bg-hover"
        >
          <.icon name={@icon} class="size-4 shrink-0 text-icon" />
          <span class="min-w-0 truncate">{@words}</span>
        </:trigger>
        <:item
          :for={item <- @items}
          id={item.id}
          icon={item.icon}
          heading={item[:heading]}
          on_pick={item.on_pick}
        >
          {item.label}
        </:item>
      </.menu>
      <.snooze_sheet id={@id} anchor={"#" <> @id <> "-button"} />
    </div>
    """
  end

  def tuck_menu(assigns) do
    assigns =
      assign(assigns, :words, if(snoozed?(assigns.tuck), do: state_words(assigns.tuck)))

    ~H"""
    <.menu id={@id} label="Snooze until">
      <:trigger
        label={if(@words, do: @words <> ". Snooze until another time", else: "Snooze until")}
        class="flex min-h-(--o-control) w-full min-w-0 items-center gap-2 rounded-md border border-transparent px-3.5 text-meta font-semibold text-ink-2 transition-colors duration-(--o-dur-fast) hover:bg-hover hover:text-ink aria-expanded:bg-hover max-desk:min-h-(--o-hit)"
      >
        <.icon name={Ontic.Icons.of(:snooze, :mini)} class="size-4 shrink-0" />
        <span class="min-w-0 truncate">{@words || "Snooze until"}</span>
      </:trigger>
      <:item :for={item <- @times} id={item.id} icon={item.icon} on_pick={item.on_pick}>
        {item.label}
      </:item>
    </.menu>
    """
  end

  attr :id, :string, required: true
  attr :anchor, :string, required: true, doc: "the button it opens at"

  defp snooze_sheet(assigns) do
    assigns = assign(assigns, :sheet, assigns.id <> "-sheet")

    ~H"""
    <.sheet
      id={@sheet}
      anchor={@anchor}
      follow
      trigger={@anchor}
      focus={"#" <> @id <> "-until"}
      role="dialog"
      aria-label="Snooze until a time"
    >
      <.form
        for={%{}}
        id={@id <> "-form"}
        phx-submit={JS.push("thread_snooze") |> close_sheet(@sheet)}
        class="grid gap-3"
      >
        <.input
          id={@id <> "-until"}
          name="until"
          type="datetime-local"
          label="Snooze until"
          value=""
        />
        <p class="text-caption text-graphite">
          The thread leaves your lists until then, or sooner if something waits on you.
        </p>
        <div class="grid grid-cols-2 gap-2 desk:flex desk:justify-end">
          <.button
            id={@id <> "-cancel"}
            type="button"
            intent={:tertiary}
            size="sm"
            phx-click={close_sheet(@sheet)}
          >
            Cancel
          </.button>
          <.button id={@id <> "-save"} type="submit" size="sm">Snooze thread</.button>
        </div>
      </.form>
    </.sheet>
    """
  end

  defp snoozed?(%{snoozed_until: %DateTime{} = until}),
    do: DateTime.compare(until, DateTime.utc_now()) == :gt

  defp snoozed?(_record), do: false

  # Records built before the tuck columns, like test fixtures, carry no settled_at key.
  defp settled?(record), do: Map.get(record, :settled_at) != nil

  @doc "What the line under the title says about a settled or snoozed thread."
  @spec tuck_words(map()) :: String.t() | nil
  def tuck_words(thread), do: if(tuck = tuck(thread), do: state_words(tuck))

  defp state_words(tuck) do
    cond do
      snoozed?(tuck) -> "Snoozed until " <> Stamp.stamp(tuck.snoozed_until)
      settled?(tuck) -> "Settled"
      true -> nil
    end
  end

  @doc "A settled thread's lamp is done's check; a snoozed one's is quiet's ring."
  @spec tuck_kind(map()) :: String.t()
  def tuck_kind(thread), do: if(snoozed?(tuck(thread)), do: "quiet", else: "done")

  # The trigger shows the state the thread is in, so the header reads it
  # without opening the menu.
  defp tuck_icon(_settled?, true), do: Ontic.Icons.of(:snooze, :mini)
  defp tuck_icon(true, _snoozed?), do: "hero-check-circle-mini"
  defp tuck_icon(_settled?, _snoozed?), do: Ontic.Icons.of(:snooze, :mini)

  defp tuck_label(_settled?, true), do: "Snoozed. Wake, settle or snooze this thread again"
  defp tuck_label(true, _snoozed?), do: "Settled. Bring this thread back or snooze it"
  defp tuck_label(_settled?, _snoozed?), do: "Snooze or settle this thread"

  # A thread with a record and no session yet reads its agent's name alone
  # under the title: the off word says nothing before anything has run, and
  # on the phone it cut the name to a few letters.
  defp quiet_start?(%{fresh: true, presence: :off, thread: %{record: %{}}}), do: true
  defp quiet_start?(_assigns), do: false

  # A plain thread's mark is its harness's; every other mark is the agent's
  # own and takes no harness here.
  # Whether the line under a project thread's title would say the title again: it leads its
  # project, or has no title yet.
  defp same_name?(%Thread{record: %{}} = thread), do: Thread.title(thread) == thread.name
  defp same_name?(_thread), do: false

  defp mark_harness(%Thread{mark: :harness, runs: %{harness: harness}}), do: harness
  defp mark_harness(_thread), do: nil

  defp head_harness(%{mark: :harness}, %{harness: harness}), do: harness
  defp head_harness(thread, _answer), do: mark_harness(thread)

  # Edit agent beside the name it edits (ontic.web.threads.req.edit_agent_inline):
  # a pencil on an agent's own chat, where nothing else edits, and the
  # adjustments icon beside a project or standalone thread's Rename pencil.
  # On a linked machine's thread it opens the sheet of req.linked_agent.
  attr :thread, :map, default: nil
  attr :linked, :boolean, default: false
  attr :icon, :string, default: "hero-adjustments-horizontal-mini"
  attr :label, :string, default: "Edit agent"
  attr :class, :string, default: nil

  @doc false
  def edit_agent(%{linked: true} = assigns) do
    ~H"""
    <.icon_button
      id="thread-definition"
      phx-click="edit_agent"
      aria-haspopup="dialog"
      icon={@icon}
      label={@label}
      title={@label}
      size="xs"
      class={["shrink-0 max-desk:hidden", @class]}
    />
    """
  end

  def edit_agent(assigns) do
    ~H"""
    <.icon_button
      id="thread-definition"
      navigate={"/agents/#{@thread.agent.slug}"}
      icon={@icon}
      label={@label}
      title={@label}
      size="xs"
      class="shrink-0 max-desk:hidden"
    />
    """
  end

  # A presence word's ink: green working, orange waiting, red stuck, gray
  # otherwise. The word carries the state; the color repeats the ring.
  # The live session's mode as its pill reads it: gate-answered runs free.
  defp mode_pill(:ask), do: :ask
  defp mode_pill(mode) when mode in [:run_free, :gate_answered], do: :run_free
  defp mode_pill(_none), do: nil

  @doc """
  The presence word in a thread's header, here and on the page of a linked machine's thread. On
  the phone and where its column is narrow it is the short word, as the count beside it says on
  whom it waits, and its mark alone where that has no room either. A screen reader always has
  the whole word.
  """
  attr :presence, :atom, required: true
  attr :offline, :boolean, default: false, doc: "a machine out of reach colors no state"
  attr :class, :any, default: nil

  def head_state(assigns) do
    [short | rest] = assigns.presence |> Presence.word() |> String.split(" ", parts: 2)
    assigns = assign(assigns, short: short, rest: rest)

    ~H"""
    <span
      id="thread-state"
      data-presence={@presence}
      class={["shrink-0 font-semibold", presence_ink(if !@offline, do: @presence), @class]}
      phx-no-format
    ><i aria-hidden="true" class={["hidden size-2 border border-current @max-[4rem]:inline-block", state_mark(@presence)]}></i><span class="@max-[4rem]:sr-only">{@short}<span :for={words <- @rest} class="max-desk:sr-only @max-[9rem]:sr-only"> {words}</span></span></span>
    """
  end

  defp state_mark(:waiting), do: "rotate-45 rounded-2xs"
  defp state_mark(presence) when presence in [:working, :stuck], do: "rounded-round bg-current"
  defp state_mark(_quiet), do: "rounded-round"

  defp presence_ink(:working), do: "text-live-ink"
  defp presence_ink(:waiting), do: "text-turn-ink"
  defp presence_ink(:stuck), do: "text-stuck-ink"
  defp presence_ink(_quiet), do: "text-graphite"

  @doc """
  The harness picker (ontic.web.threads.req.harness_select,
  ontic.web.threads.req.harness_marks): a button that shows the pair, the
  harness's mark and name in its color with the profile as a muted tag, and
  opens a menu of every signed-in pair drawn the same
  way, the current one checked. A pick sends `pick_harness` with
  "harness:profile". The button shows the pick waiting on the mid-turn
  confirm, else the saved pair, so a Cancel moves it back.

  It is a `Surfaces.menu/1`, so the shared .Overlay hook runs it: the
  trigger opens it on the checked pair, the arrows, Home and End move,
  Enter or Space picks, Escape, Tab or a pointer down outside closes it
  (never a tap on a toast), and a pick or Escape hands focus back to the
  button. The list scrolls past the room the viewport leaves. `up` opens
  it above the button, full width, as Session info's phone sheet needs.
  """
  attr :id, :string, required: true
  attr :pairs, :list, required: true
  attr :profile_domains, :map, default: %{}
  attr :thread, :map, required: true
  attr :up, :boolean, default: false
  attr :class, :any, default: nil

  def harness_picker(assigns) do
    %{harness: harness, profile: profile} = assigns.thread.version

    rows =
      for p <- assigns.pairs do
        pair = "#{p.harness}:#{p.profile}"

        Map.merge(p, %{
          value: pair,
          own?: pair == "#{harness}:#{profile}",
          domain: assigns.profile_domains[{p.harness, p.profile}],
          pick: JS.push("pick_harness", value: %{pair: pair})
        })
      end

    assigns =
      assign(assigns,
        name: assigns.thread.name,
        harness: harness,
        profile: profile,
        domain: assigns.profile_domains[{harness, profile}],
        rows: rows
      )

    login_menu(assigns)
  end

  defp login_menu(assigns) do
    ~H"""
    <.menu id={@id} label={"Run #{@name} on"} title up={@up} class={@class}>
      <:trigger
        label={"Runs on #{Thread.pair_label(@harness, @profile)}. Switch harness"}
        class="flex h-(--o-control) w-full min-w-0 items-center gap-2 rounded-md border border-line-strong bg-raised pr-2 pl-3 text-meta shadow-xs transition-colors duration-(--o-dur-fast) hover:bg-hover aria-expanded:bg-hover max-desk:h-(--o-hit)"
      >
        <.pair harness={@harness} profile={@profile} domain={@domain || :work} />
      </:trigger>
      <:item :for={p <- @rows} value={p.value} checked={p.own?} on_pick={p.pick}>
        <.pair
          harness={p.harness}
          profile={p.profile}
          domain={p.domain || :work}
          account={p.account}
        />
      </:item>
      <:note>Switching ends the live session.</:note>
    </.menu>
    """
  end

  @doc """
  Where a thread runs now, as its composer's switches read it
  (ontic.web.threads.req.composer_switch): its harness, profile, model,
  effort, service tier and access program. A project thread's effort is its own pick; a
  chat agent's is its definition's, and only a thread picks a tier or a program.
  """
  @spec current_runs(Thread.t()) :: %{
          harness: atom(),
          profile: String.t(),
          model: String.t() | nil,
          effort: atom() | nil,
          service_tier: String.t() | nil,
          access_program: String.t() | nil
        }
  def current_runs(%Thread{version: version} = thread) do
    %{
      harness: version.harness,
      profile: version.profile,
      model: version.model,
      effort: effort_of(thread),
      service_tier: tier_of(thread),
      access_program: program_of(thread)
    }
  end

  defp effort_of(%Thread{record: %{effort: effort}}), do: effort
  defp effort_of(%Thread{version: version}), do: Map.get(version, :effort)

  defp tier_of(%Thread{record: %{service_tier: tier}}), do: tier
  defp tier_of(_thread), do: nil

  defp program_of(%Thread{record: %{access_program: program}}), do: program
  defp program_of(_thread), do: nil

  # The effort a thread runs at for its runs_on line: its own pick, its
  # definition's, or the session's a worker runs on.
  defp runs_effort(%Thread{record: %{}} = thread), do: effort_of(thread)
  defp runs_effort(%Thread{version: %{}} = thread), do: effort_of(thread)
  defp runs_effort(%Thread{runs: runs}), do: runs[:effort]

  @doc """
  The composer's harness, model and profile switch
  (ontic.web.threads.req.composer_switch), `#composer-model-picker`: a
  `Surfaces.menu/1` whose trigger shows the harness's mark, the model's
  label from the profile's catalog ("Opus 5.5") and the profile's tag (on
  the phone the short name and the domain's mark alone, the whole
  sentence in its aria-label). On the phone it opens the model sheet.
  On the desk it opens upward on, in order:

    * the current models of the thread's harness and profile
      (`Ontic.Harness.Models.entries/2`), the current one checked;
    * Older versions (n), a `stay` item that turns the menu to a page of
      the older versions in place, with Back first;
    * Profile: every profile of this harness the thread may run on, each
      as its tag and the account it is signed in with, the current one
      checked, when there is more than one or its account is known (never
      for Antigravity); a pick keeps the model where that profile's
      catalog has it, else takes its default;
    * Other harnesses, each other harness this host runs (`harnesses`)
      that the thread may run on (`pairs`), with the model a move takes.

  Every pick sends `pick_model` with "harness:profile:model". The note
  names the profiles that can't run now (`refused`), with the way out,
  and says a switch ends the session when one is `live`.
  """
  attr :id, :string, default: "composer-model-picker"
  attr :thread, :map, required: true
  attr :pairs, :list, required: true
  attr :refused, :list, default: [], doc: "{harness, profile, reason} of each that cannot run now"
  attr :profile_domains, :map, default: %{}
  attr :harnesses, :list, required: true, doc: "the harnesses this host runs"
  attr :live, :boolean, default: false, doc: "whether a session runs now"

  attr :headroom, :map,
    default: nil,
    doc:
      "each profile's headroom in percent (`OnticWeb.ThreadLive.Quota`): the Profile group lists the roomiest first, each with what it has left"

  def model_switch(assigns) do
    runs = current_runs(assigns.thread)
    runs = Map.put(runs, :domain, Map.get(assigns.profile_domains, {runs.harness, runs.profile}))
    runs = Map.put(runs, :account, account_in(assigns.pairs, runs.harness, runs.profile))

    active? =
      Enum.any?(
        assigns.pairs,
        &(&1.harness == runs.harness and
            Profiles.same_login?(runs.harness, &1.profile, runs.profile))
      )

    {current, older} = if active?, do: choice_entries(runs), else: {[], []}
    antigravity? = runs.harness == :antigravity

    profiles =
      if antigravity?,
        do: [],
        else:
          runs
          |> profile_choices(assigns.pairs, assigns.headroom)
          |> marked(runs.harness, runs.profile, assigns.profile_domains)

    refused =
      if antigravity?,
        do: [],
        else: for({h, p, why} <- assigns.refused, h == runs.harness, do: {p, why})

    assigns =
      assign(assigns,
        runs: runs,
        current: current,
        older: older,
        profiles: if(not active? or worth_listing?(profiles), do: profiles, else: []),
        others: other_harnesses(runs, assigns.pairs, assigns.harnesses),
        note: model_note(refused, assigns.live)
      )

    model_menu(assigns)
  end

  defp model_menu(assigns) do
    ~H"""
    <.menu
      id={@id}
      label="Model"
      up
      class="min-w-0"
      phone_open={JS.push("open_composer_picker", value: %{picker: "model"})}
      phone_target="composer-model-sheet"
    >
      <:trigger
        label={"Runs on #{model_text(@runs)}. Switch model"}
        class={switch_trigger()}
        chevron="hero-chevron-down-micro"
      >
        <.harness_mark harness={@runs.harness} />
        <%!-- The mark already names the family, so the phone drops it: "Opus", "4 Neon". --%>
        <span data-switch-word class="min-w-0 truncate whitespace-nowrap max-desk:hidden">
          {model_words(@runs)}
        </span>
        <%!-- The short name is a word or two; on the phone's one tools row it
             still gives way first, so the row never wraps. --%>
        <span data-model-word class="min-w-0 truncate whitespace-nowrap desk:hidden">
          {short_model_words(@runs)}
        </span>
        <%!-- Open, the trigger's ink fill takes the tag: no well under canvas text. --%>
        <.profile_tag
          :if={profile_shown?(@runs)}
          profile={@runs.profile}
          account={@runs.account}
          short
          domain={@runs.domain}
          class="max-w-48! whitespace-nowrap group-aria-expanded:bg-transparent max-desk:hidden"
        />
        <.domain_mark
          :if={profile_shown?(@runs) && @runs.domain}
          domain={@runs.domain}
          class="desk:hidden"
        />
      </:trigger>
      <:item
        :for={entry <- @current}
        value={"#{@runs.harness}:#{@runs.profile}:#{entry.id}"}
        checked={entry.id == @runs.model}
        on_pick={
          pick_option("pick_model", value: %{pick: "#{@runs.harness}:#{@runs.profile}:#{entry.id}"})
        }
      >
        <.harness_mark harness={@runs.harness} />
        <span class="whitespace-nowrap max-desk:min-w-0 max-desk:truncate">{entry.label}</span>
        <.daybreak_mark entry={entry} />
      </:item>
      <:item
        :if={@older != []}
        id={@id <> "-older"}
        value="older"
        stay
        on_pick={menu_page(@id, "older")}
      >
        <span class="flex w-full items-center gap-2 whitespace-nowrap">
          Older versions
          <ShellComponents.badge tone={:quiet}>{length(@older)}</ShellComponents.badge>
          <.icon name="hero-chevron-right-micro" class="ml-auto size-4 shrink-0 text-icon" />
        </span>
      </:item>
      <:item
        :if={@older != []}
        id={@id <> "-back"}
        value="back"
        page="older"
        stay
        icon="hero-chevron-left-micro"
        on_pick={menu_page(@id, "main")}
      >
        <span class="whitespace-nowrap">Back to current models</span>
      </:item>
      <:item
        :for={entry <- @older}
        value={"#{@runs.harness}:#{@runs.profile}:#{entry.id}"}
        page="older"
        checked={entry.id == @runs.model}
        on_pick={
          pick_option("pick_model", value: %{pick: "#{@runs.harness}:#{@runs.profile}:#{entry.id}"})
        }
      >
        <.harness_mark harness={@runs.harness} />
        <span class="whitespace-nowrap max-desk:min-w-0 max-desk:truncate">{entry.label}</span>
        <.daybreak_mark entry={entry} />
      </:item>
      <:item
        :for={{choice, i} <- Enum.with_index(@profiles)}
        value={choice.value}
        heading={i == 0 && "Profile"}
        checked={choice.own?}
        on_pick={pick_option("pick_model", value: %{pick: choice.value})}
      >
        <.profile_tag
          profile={choice.profile}
          account={choice.account}
          domain={choice.domain}
          class={
            if(choice.account,
              do: "[&>span]:whitespace-normal [&>span]:wrap-anywhere",
              else: "whitespace-nowrap"
            )
          }
        />
        <span :if={choice.left} class="ml-auto pl-3 whitespace-nowrap text-graphite tabular-nums">
          {choice.left}% left
        </span>
      </:item>
      <:item
        :for={{other, i} <- Enum.with_index(@others)}
        value={other.value}
        heading={i == 0 && "Other harnesses"}
        on_pick={pick_option("pick_model", value: %{pick: other.value})}
      >
        <.harness_name harness={other.harness} />
        <%!-- An account too long for the row takes the line under the model. --%>
        <span class="flex min-w-0 flex-wrap items-center gap-x-2 whitespace-nowrap text-graphite">
          <span class="max-desk:min-w-0 max-desk:truncate">{other.words}</span>
          <span
            :if={other.account}
            class="min-w-0 whitespace-normal wrap-anywhere"
            title={other.account}
          >
            {other.account}
          </span>
        </span>
      </:item>
      <:note :if={@note != []}>
        <span :for={line <- @note} class="block">{line}</span>
      </:note>
    </.menu>
    """
  end

  @doc """
  The composer's effort switch (ontic.web.threads.req.composer_switch),
  `#composer-effort-picker`: a `Surfaces.menu/1` beside the model switch
  whose trigger shows the effort level and opens a phone sheet or a
  desktop menu with Default and the levels the picked model takes (`Ontic.Harness.Models.efforts/3`), the
  current one checked. Default names the level it runs at when Ontic can
  tell ("Default (High)", `Models.default_effort/3`), and the trigger's
  barbell (`Controls.effort_glyph/1`) carries that level's plates. A model
  that takes no level shows no switch. A pick sends `pick_effort` with the
  level, or "" for the model's default.
  """
  attr :id, :string, default: "composer-effort-picker"
  attr :thread, :map, required: true

  def effort_switch(assigns) do
    runs = current_runs(assigns.thread)

    current = runs.effort && to_string(runs.effort)
    default = Models.default_effort(runs.harness, runs.profile, runs.model)

    assigns =
      assign(assigns,
        current: current,
        default: default,
        levels: Models.efforts(runs.harness, runs.profile, runs.model)
      )

    effort_menu(assigns)
  end

  defp effort_menu(assigns) do
    ~H"""
    <.menu
      :if={@levels != []}
      id={@id}
      label="Effort"
      up
      class="shrink-0"
      phone_open={JS.push("open_composer_picker", value: %{picker: "effort"})}
      phone_target="composer-effort-sheet"
    >
      <:trigger
        label={"Effort #{Models.effort_label(@current, @default)}. Change effort"}
        class={switch_trigger()}
        chevron="hero-chevron-down-micro"
      >
        <%!-- The phone's switch row is short, so the model's label gets the
             barbell's room, and Default drops the level it names; the
             label and the menu still name it. --%>
        <.effort_glyph level={@current || @default} class="size-3.5 text-icon max-desk:hidden" />
        <span data-switch-word class="whitespace-nowrap max-desk:hidden">
          {Models.effort_label(@current, @default)}
        </span>
        <span class="whitespace-nowrap desk:hidden" data-effort-word>
          {Models.effort_label(@current)}
        </span>
      </:trigger>
      <:item
        :for={level <- [nil | @levels]}
        value={level || "default"}
        checked={level == @current}
        on_pick={pick_option("pick_effort", value: %{effort: level || ""})}
        class="whitespace-nowrap"
      >
        <.effort_glyph level={level || @default} class="size-3.5 text-icon" />
        {Models.effort_label(level, @default)}
      </:item>
      <:note>Default runs at the model's own level.</:note>
    </.menu>
    """
  end

  @doc "The phone model picker browses a harness and profile before a model is picked."
  attr :thread, :map, required: true
  attr :harness, :atom, required: true
  attr :profile, :string, required: true
  attr :pairs, :list, required: true
  attr :harnesses, :list, required: true
  attr :profile_domains, :map, required: true
  attr :refused, :list, required: true
  attr :headroom, :map, default: nil
  attr :live, :boolean, default: false

  def model_sheet(assigns) do
    runs = current_runs(assigns.thread)
    %{harness: harness, profile: profile} = assigns
    active? = runs.harness == harness
    selected = if active? and Profiles.same_login?(harness, runs.profile, profile), do: runs.model
    {current, older} = choice_entries(%{harness: harness, profile: profile, model: selected})
    tabs = Enum.map(assigns.harnesses, &%{value: &1, label: Models.name(&1), harness: &1})

    profiles =
      %{runs | harness: harness}
      |> profile_choices(assigns.pairs, assigns.headroom)
      |> marked(harness, profile, assigns.profile_domains)

    refused = for {^harness, profile, reason} <- assigns.refused, do: {profile, reason}

    assigns =
      assign(assigns,
        tabs: tabs,
        active?: active?,
        selected: selected,
        current: current,
        older: older,
        profiles:
          if(harness != :antigravity and worth_listing?(profiles), do: profiles, else: []),
        note: model_note(refused, assigns.live)
      )

    model_choices(assigns)
  end

  defp model_choices(%{harness: harness, profile: profile} = assigns) do
    older_id = "composer-older-#{harness}-#{Base.encode16(profile || "", case: :lower)}"
    assigns = assign(assigns, :older_id, older_id)

    ~H"""
    <.composer_picker_sheet id="composer-model-sheet" picker="model" title="Model">
      <.segmented
        id="composer-model-harness"
        label="Harness"
        options={@tabs}
        value={@harness}
        name="harness"
        on_pick="browse_composer_harness"
        size="sm"
        wrap
      />
      <div
        :if={@profiles != []}
        id="composer-model-profiles"
        role="group"
        aria-labelledby="composer-model-profiles-title"
        class="border-b border-line pb-2"
      >
        <h3
          id="composer-model-profiles-title"
          class="px-2.5 pt-1 text-caption font-semibold text-ink-2"
        >
          Profile
        </h3>
        <.composer_choice
          :for={choice <- @profiles}
          id={"composer-profile-" <> choice.profile}
          value={choice.value}
          checked={choice.own?}
          on_pick={
            if(@active?,
              do: pick_option("pick_model", value: %{pick: choice.value}),
              else: JS.push("browse_composer_profile", value: %{profile: choice.profile})
            )
          }
        >
          <span class="flex min-w-0 flex-wrap items-center gap-x-2">
            <.profile_tag
              profile={choice.profile}
              account={choice.account}
              domain={choice.domain}
              class="min-w-0 shrink! [&>span]:whitespace-normal [&>span]:wrap-anywhere"
            />
          </span>
          <span :if={choice.left != nil} class="shrink-0 font-normal text-ink-2 tabular-nums">
            {choice.left}% left
          </span>
        </.composer_choice>
      </div>
      <div id="composer-current-models">
        <.model_sheet_row
          :for={entry <- @current}
          entry={entry}
          harness={@harness}
          profile={@profile}
          checked={entry.id == @selected}
        />
      </div>
      <div :if={@older != []} class="border-t border-line pt-1">
        <.disclosure_button
          id={@older_id}
          controls={@older_id <> "-models"}
          class="group min-h-(--o-hit) w-full justify-start gap-2"
        >
          Older versions
          <ShellComponents.badge tone={:quiet}>{length(@older)}</ShellComponents.badge>
          <.icon
            name="hero-chevron-right-micro"
            class="ml-auto size-4 shrink-0 text-icon group-aria-expanded:rotate-90"
          />
        </.disclosure_button>
        <div id={@older_id <> "-models"} class="hidden">
          <.model_sheet_row
            :for={entry <- @older}
            entry={entry}
            harness={@harness}
            profile={@profile}
            checked={false}
          />
        </div>
      </div>
      <:note :if={@note != []}>
        <span :for={line <- @note} class="block">{line}</span>
      </:note>
    </.composer_picker_sheet>
    """
  end

  attr :entry, :map, required: true
  attr :harness, :atom, required: true
  attr :profile, :string, required: true
  attr :checked, :boolean, required: true

  defp model_sheet_row(assigns) do
    assigns = assign(assigns, :value, "#{assigns.harness}:#{assigns.profile}:#{assigns.entry.id}")

    ~H"""
    <.composer_choice
      value={@value}
      checked={@checked}
      on_pick={pick_option("pick_model", value: %{pick: @value})}
    >
      <.harness_mark harness={@harness} />
      {@entry.label}
      <.daybreak_mark entry={@entry} />
    </.composer_choice>
    """
  end

  @doc "The phone effort picker lists the levels the current model takes."
  attr :thread, :map, required: true

  def effort_sheet(assigns) do
    runs = current_runs(assigns.thread)

    assigns =
      assign(assigns,
        current: runs.effort && to_string(runs.effort),
        default: Models.default_effort(runs.harness, runs.profile, runs.model),
        levels: Models.efforts(runs.harness, runs.profile, runs.model)
      )

    effort_levels(assigns)
  end

  defp effort_levels(assigns) do
    ~H"""
    <.composer_picker_sheet id="composer-effort-sheet" picker="effort" title="Effort">
      <div id="composer-effort-levels">
        <.composer_choice
          :for={level <- [nil | @levels]}
          value={level || "default"}
          checked={level == @current}
          on_pick={pick_option("pick_effort", value: %{effort: level || ""})}
        >
          <.effort_glyph level={level || @default} class="size-4 text-icon" />
          {Models.effort_label(level, @default)}
        </.composer_choice>
      </div>
      <:note>Default runs at the model's own level.</:note>
    </.composer_picker_sheet>
    """
  end

  attr :id, :string, required: true
  attr :picker, :string, required: true
  attr :title, :string, required: true
  slot :inner_block, required: true
  slot :note

  defp composer_picker_sheet(assigns) do
    assigns = assign(assigns, :trigger, "composer-#{assigns.picker}-picker-button")

    ~H"""
    <.sheet
      id={@id}
      desk={:none}
      width={:panel}
      trigger={"#" <> @trigger}
      data-opener={@trigger}
      close="close_composer_picker"
      header_clear
      pad={false}
      role="dialog"
      aria-modal="true"
      aria-labelledby={@id <> "-title"}
    >
      <h2 id={@id <> "-title"} class="shrink-0 px-4 pt-2 pb-3 text-lead font-semibold text-ink">
        {@title}
      </h2>
      <div class="min-h-0 space-y-2 overflow-y-auto overscroll-contain px-3 pb-safe-sheet">
        {render_slot(@inner_block)}
        <p
          :if={@note != []}
          class="border-t border-line px-2.5 pt-2 text-meta text-pretty text-graphite"
        >
          {render_slot(@note)}
        </p>
      </div>
    </.sheet>
    """
  end

  defp pick_option(event, opts) do
    JS.dispatch("composer:resume", to: "#composer-input") |> JS.push(event, opts)
  end

  attr :id, :string, default: nil
  attr :value, :string, required: true
  attr :checked, :boolean, required: true
  attr :on_pick, :any, required: true
  slot :inner_block, required: true

  defp composer_choice(assigns) do
    ~H"""
    <.button
      id={@id}
      type="button"
      intent={:tertiary}
      size="xs"
      data-value={@value}
      aria-current={@checked && "true"}
      phx-click={@on_pick}
      class={[
        current_bar(:row),
        "w-full min-h-(--o-hit) justify-start gap-2 wrap-anywhere whitespace-normal text-left"
      ]}
    >
      {render_slot(@inner_block)}
      <.icon :if={@checked} name="hero-check-mini" class="ml-auto size-4 shrink-0 text-icon" />
    </.button>
    """
  end

  @doc """
  The composer's Fast control (ontic.web.threads.req.fast_tier),
  `#composer-fast`, right of the effort switch: shown only when the
  thread's model offers a service tier beside its default
  (`Ontic.Harness.Models.tiers/3`), and absent, never disabled, when it
  offers none. A bolt marks it, since it trades for speed. One tier is a
  pressed toggle, the bolt alone at every width with the tier's name ("Fast")
  on hover and to a screen reader, outlined while off and filled with an ink
  ring while on; two or more are a menu with Default first. A pick sends `pick_tier` with the
  tier's id, or "" for the default.
  """
  attr :id, :string, default: "composer-fast"
  attr :thread, :map, required: true

  def fast_switch(assigns) do
    runs = current_runs(assigns.thread)

    assigns =
      assign(assigns,
        harness: runs.harness,
        tier: runs.service_tier,
        tiers: thread_tiers(assigns.thread, runs)
      )

    ~H"""
    <.tier_switch id={@id} harness={@harness} tiers={@tiers} tier={@tier} />
    """
  end

  # A subscription pays for Claude's fast mode on top of the plan.
  @fast_cost "Claude bills Fast as extra usage, not from your plan"

  attr :id, :string, required: true
  attr :harness, :atom, required: true
  attr :tiers, :list, required: true
  attr :tier, :string, default: nil
  attr :linked, :boolean, default: false

  # On Claude the hint of the button says what Fast costs while it is off. The
  # phone has no hint, so turning it on shows the same line under the composer
  # until it is off again or the next message goes out.
  defp tier_switch(assigns) do
    assigns = assign(assigns, cost: if(assigns.harness == :claude, do: @fast_cost))

    ~H"""
    <%= case @tiers do %>
      <% [] -> %>
      <% [tier] -> %>
        <%!-- A bordered bolt off and a lit one on, named on hover and to a screen
             reader. type="button" keeps a click from submitting the composer
             form around it. --%>
        <.button
          id={@id}
          type="button"
          intent={:secondary}
          size="xs"
          pressed={@tier == tier.id}
          data-no-optimistic={@linked}
          aria-label={tier.name}
          title={(@tier != tier.id && @cost) || tier.name}
          phx-click={
            if(@tier == tier.id,
              do: JS.hide(to: "#composer-fast-cost"),
              else: JS.show(to: "#composer-fast-cost")
            )
            |> JS.push("pick_tier",
              value: %{tier: if(@tier == tier.id, do: "", else: tier.id)}
            )
          }
          class="shrink-0"
        >
          <.icon name="hero-bolt-micro" class="size-3.5 shrink-0 max-desk:size-4" />
        </.button>
      <% tiers -> %>
        <.menu id={@id} label="Speed" up class="shrink-0">
          <:trigger
            label={"Speed #{tier_name(tiers, @tier)}. Change speed"}
            class={switch_trigger()}
            chevron="hero-chevron-down-micro"
          >
            <.icon name="hero-bolt-micro" class="size-3.5 shrink-0 text-icon" />
            <span class="max-desk:hidden">{tier_name(tiers, @tier)}</span>
          </:trigger>
          <:item
            :for={tier <- [%{id: nil, name: "Default"} | tiers]}
            value={tier.id || "default"}
            checked={tier.id == @tier}
            on_pick={JS.push("pick_tier", value: %{tier: tier.id || ""})}
          >
            {tier.name}
          </:item>
        </.menu>
    <% end %>
    """
  end

  @doc """
  The composer's Daybreak toggle (ontic.web.threads.req.daybreak),
  `#composer-daybreak`, right of Fast: shown only when the thread's login has Codex's
  Daybreak for its model (`Ontic.Harness.Models.daybreak/3`), or while it is on, and
  absent, never disabled, otherwise. It is the sunrise alone, as Fast is the bolt. A tap sends `pick_daybreak` with "on" or "".
  """
  attr :id, :string, default: "composer-daybreak"
  attr :thread, :map, required: true

  def daybreak_switch(assigns) do
    assigns = assign(assigns, on?: daybreak(assigns.thread, current_runs(assigns.thread)))

    ~H"""
    <.daybreak_toggle id={@id} on?={@on?} />
    """
  end

  attr :id, :string, required: true
  attr :on?, :boolean, required: true, doc: "nil where the thread has no Daybreak"
  attr :linked, :boolean, default: false

  defp daybreak_toggle(assigns) do
    ~H"""
    <.button
      :if={@on? != nil}
      id={@id}
      type="button"
      intent={:secondary}
      size="xs"
      pressed={@on?}
      aria-label="Daybreak"
      title="Daybreak: Codex's access for security work"
      data-no-optimistic={@linked}
      phx-click={JS.push("pick_daybreak", value: %{daybreak: if(@on?, do: "", else: "on")})}
      class="shrink-0"
    >
      <.daybreak_glyph class="size-3.5 max-desk:size-4" />
    </.button>
    """
  end

  # Whether Daybreak is on for the thread, and nil where its login has none for its model.
  defp daybreak(_thread, %{access_program: "" <> _}), do: true

  defp daybreak(%Thread{record: %{}}, runs),
    do: if(Models.daybreak(runs.harness, runs.profile, runs.model), do: false)

  defp daybreak(_thread, _runs), do: nil

  # Beside a model the login has Daybreak for, or one that a helper runs with it.
  attr :entry, :map, required: true

  defp daybreak_mark(assigns) do
    ~H"""
    <span :if={@entry[:daybreak]} title="Daybreak" class="inline-flex shrink-0 text-icon">
      <.daybreak_glyph />
      <span class="sr-only">Daybreak</span>
    </span>
    """
  end

  defp fast_cost, do: @fast_cost

  # Only a thread picks a tier; a chat agent's own chat runs at the default.
  defp thread_tiers(%Thread{record: %{}}, runs),
    do: Models.tiers(runs.harness, runs.profile, runs.model)

  defp thread_tiers(_thread, _runs), do: []

  defp tier_name(tiers, id),
    do: Enum.find_value(tiers, "Default", &(&1.id == id && &1.name))

  # The note under the model menu: which profiles can't run now and why, then
  # that a switch ends the live session.
  defp model_note(refused, live) do
    refusals =
      refused
      |> Enum.group_by(&elem(&1, 1), &elem(&1, 0))
      |> Enum.map(fn
        {why, [name]} -> "#{name} can't run this thread. #{why}"
        {why, names} -> "#{and_list(names)} can't run this thread. #{why}"
      end)

    refusals ++ if(live, do: ["Switching ends this session after its turn."], else: [])
  end

  defp and_list([name]), do: name

  defp and_list(names) do
    {init, [last]} = Enum.split(names, -1)
    Enum.join(init, ", ") <> " and " <> last
  end

  defp profile_shown?(%{harness: :antigravity}), do: false
  defp profile_shown?(%{profile: profile}), do: is_binary(profile)

  # Open, the trigger takes the soft fill of an open button. A button sizes to its content, so w-full lets
  # the model's label truncate when its menu shrinks on a narrow card.
  @doc "The look of a switch in the composer: harness and model, effort, speed and place."
  def switch_trigger,
    do:
      "group flex h-8 w-full min-w-0 items-center gap-1.5 rounded-md pr-1.5 pl-2 max-desk:gap-1 max-desk:px-1.5 text-meta font-medium text-ink-2 transition-colors duration-(--o-dur-fast) hover:bg-hover hover:text-ink aria-expanded:bg-hover aria-expanded:text-ink max-desk:h-(--o-hit)"

  # The current and older models of the thread's harness and profile, its
  # own model kept with the current ones, even when it is older.
  defp choice_entries(%{harness: harness, profile: profile, model: model}) do
    {older, current} =
      harness |> Models.entries(profile) |> Enum.split_with(&(&1.older? and &1.id != model))

    if model == nil or Enum.any?(current, &(&1.id == model)),
      do: {current, older},
      else: {current ++ [%{id: model, label: Models.label(model)}], older}
  end

  @doc """
  The quick switches' rows for another machine's page, from this machine's
  catalogs and logins: the models of the thread's harness and profile, then
  each other profile and harness the thread may run on, by the value a tap
  sends back, and the efforts the model takes. `logins` holds every login of `pairs`
  with its account, its domain and its models, and those of `refused` with the reason.
  """
  @spec switch_json(map(), {[map()], [tuple()], map()}, [atom()]) :: map()
  def switch_json(thread, {pairs, refused, domains}, harnesses) do
    runs = current_runs(thread)

    pair? =
      &(&1.harness == runs.harness and
          Profiles.same_login?(runs.harness, &1.profile, runs.profile))

    {current, older} = if Enum.any?(pairs, pair?), do: choice_entries(runs), else: {[], []}

    models =
      for {entries, older?} <- [{current, false}, {older, true}], entry <- entries do
        %{
          "value" => "#{runs.harness}:#{runs.profile}:#{entry.id}",
          "label" => entry.label,
          "current" => entry.id == runs.model,
          "older" => older?,
          "daybreak" => entry[:daybreak] != nil
        }
      end

    profiles =
      for choice <- profile_choices(runs, pairs, nil),
          not Profiles.same_login?(runs.harness, choice.profile, runs.profile) do
        %{
          "value" => choice.value,
          "harness" => to_string(runs.harness),
          "label" => Thread.pair_label(runs.harness, choice.profile, choice.account),
          "note" => nil
        }
      end

    others =
      for other <- other_harnesses(runs, pairs, harnesses) do
        %{
          "value" => other.value,
          "harness" => to_string(other.harness),
          "label" => Models.name(other.harness),
          "note" => other.words
        }
      end

    %{
      "label" => model_words(runs),
      "models" => models,
      "others" => profiles ++ others,
      "logins" => logins_json(runs, pairs, domains) ++ refused_json(refused),
      "tier" => runs.service_tier,
      "daybreak" => daybreak(thread, runs),
      "tiers" => for(t <- thread_tiers(thread, runs), do: %{"id" => t.id, "name" => t.name}),
      "effort" => runs.effort && to_string(runs.effort),
      "efforts" => Models.efforts(runs.harness, runs.profile, runs.model),
      "default_effort" => Models.default_effort(runs.harness, runs.profile, runs.model)
    }
  end

  defp logins_json(runs, pairs, domains) do
    for harness <- pairs |> Enum.map(& &1.harness) |> Enum.uniq(),
        choice <- harness |> moved(runs) |> profile_choices(pairs, nil),
        choice <- marked([choice], harness, runs.profile, domains) do
      own? = harness == runs.harness and choice.own?
      kept = if own?, do: runs.model
      {current, older} = choice_entries(%{harness: harness, profile: choice.profile, model: kept})

      %{
        "harness" => harness,
        "profile" => choice.profile,
        "value" => choice.value,
        "account" => choice.account,
        "domain" => choice.domain,
        "own" => own?,
        "models" =>
          for {entries, older?} <- [{current, false}, {older, true}], entry <- entries do
            %{
              "id" => entry.id,
              "label" => entry.label,
              "older" => older?,
              "daybreak" => entry[:daybreak] != nil
            }
          end
      }
    end
  end

  # A move to another harness takes that one's default model.
  defp moved(harness, %{harness: harness} = runs), do: runs

  defp moved(harness, runs),
    do: %{runs | harness: harness, model: Models.default_model(harness)}

  # The words are read on another machine, so they name this one.
  defp refused_json(refused) do
    for {harness, profile, reason} <- refused do
      reason = String.replace(reason, "this machine", Ontic.Instances.name())
      %{"harness" => harness, "profile" => profile, "reason" => reason}
    end
  end

  @doc """
  The quick switches of a thread on another machine
  (ontic.web.threads.req.remote_thread): `model_switch/1` and `effort_switch/1`, drawn
  from the rows that machine sent (`switch_json/3`), with the same events. `headroom` is
  what this machine knows each login has left, by harness and profile.
  """
  attr :runs, :map, required: true
  attr :switch, :map, required: true
  attr :headroom, :map, default: %{}
  attr :live, :boolean, default: false

  def remote_switch(assigns) do
    %{runs: runs, switch: switch} = assigns
    {older, current} = Enum.split_with(switch.models, & &1.older)
    profiles = linked_choices(switch, runs.harness, assigns.headroom)

    assigns =
      assign(assigns,
        id: "composer-model-picker",
        runs: linked_runs(runs, switch),
        current: current,
        older: older,
        profiles: if(current == [] or worth_listing?(profiles), do: profiles, else: []),
        others: Enum.reject(switch.others, &(&1.harness == runs.harness)),
        note: linked_note(switch, runs.harness, assigns.live)
      )

    ~H"""
    <.model_menu
      :if={@current != [] or @profiles != [] or @others != []}
      id={@id}
      runs={@runs}
      current={@current}
      older={@older}
      profiles={@profiles}
      others={@others}
      note={@note}
    />
    <.effort_menu
      id="composer-effort-picker"
      current={@switch.effort}
      default={@switch.default_effort}
      levels={@switch.efforts}
    />
    <.tier_switch
      id="composer-fast"
      harness={@runs.harness}
      tiers={@switch.tiers}
      tier={@switch.tier}
      linked
    />
    <.daybreak_toggle id="composer-daybreak" on?={@switch[:daybreak]} linked />
    """
  end

  @doc """
  The phone sheets of `remote_switch/1`: `model_sheet/1` on the login that `picker` names, or
  `effort_sheet/1`.
  """
  attr :picker, :any, required: true, doc: "the harness and profile it browses, or :effort"
  attr :runs, :map, required: true
  attr :switch, :map, required: true
  attr :headroom, :map, default: %{}
  attr :live, :boolean, default: false

  def remote_sheet(%{picker: :effort} = assigns) do
    ~H"""
    <.effort_levels
      current={@switch.effort}
      default={@switch.default_effort}
      levels={@switch.efforts}
    />
    """
  end

  def remote_sheet(assigns) do
    %{picker: %{harness: harness, profile: profile}, runs: runs, switch: switch} = assigns
    choices = linked_choices(switch, harness, assigns.headroom)
    login = Enum.find(choices, %{models: []}, &(&1.profile == profile))
    {older, current} = Enum.split_with(login.models, & &1.older)

    assigns =
      assign(assigns,
        tabs:
          for(h <- linked_harnesses(switch), do: %{value: h, label: Models.name(h), harness: h}),
        harness: harness,
        profile: profile,
        active?: harness == runs.harness,
        selected: if(login[:own?], do: linked_runs(runs, switch).model),
        current: current,
        older: older,
        profiles:
          if(harness != :antigravity and worth_listing?(choices),
            do: Enum.map(choices, &%{&1 | own?: &1.profile == profile}),
            else: []
          ),
        note: linked_note(switch, harness, assigns.live)
      )

    ~H"""
    <.model_choices
      tabs={@tabs}
      harness={@harness}
      profile={@profile}
      active?={@active?}
      selected={@selected}
      current={@current}
      older={@older}
      profiles={@profiles}
      note={@note}
    />
    """
  end

  @doc "The harnesses a linked thread can move to, in the order of a thread here."
  @spec linked_harnesses(map()) :: [atom()]
  def linked_harnesses(switch) do
    can = for %{reason: nil, harness: harness} <- switch.logins, do: harness
    Enum.filter(Models.harnesses(), &(&1 in can))
  end

  defp linked_runs(runs, switch) do
    own = Enum.find(switch.logins, %{}, & &1.own?)
    model = Enum.find_value(switch.models, runs[:model], &(&1.current && &1.id))

    %{
      harness: runs.harness,
      profile: runs[:profile],
      domain: runs[:domain],
      account: own[:account],
      model: model,
      told: switch.label
    }
  end

  defp linked_choices(switch, harness, headroom) do
    left = headroom[harness] || %{}

    choices =
      for %{harness: ^harness, reason: nil} = login <- switch.logins,
          do: Map.put(login, :left, left[login.profile])

    if left == %{}, do: choices, else: Enum.sort_by(choices, &(&1.left || -1), :desc)
  end

  defp linked_note(switch, harness, live) do
    refused =
      for %{harness: ^harness, reason: "" <> _ = why, profile: name} <- switch.logins,
          do: {name, why}

    model_note(refused, live)
  end

  @doc """
  Session info's login picker for a thread of a linked machine: `harness_picker/1` with every
  login that machine sent (`switch_json/3`). A pick runs the thread there on that login's
  model.
  """
  attr :runs, :map, required: true
  attr :name, :string, required: true
  attr :switch, :map, required: true

  def remote_harness_picker(assigns) do
    rows =
      for %{reason: nil} = login <- assigns.switch.logins,
          do: Map.put(login, :pick, JS.push("pick_model", value: %{pick: login.value}))

    assigns =
      assign(assigns,
        id: "harness-select-phone",
        up: true,
        class: "desk:mr-auto",
        harness: assigns.runs.harness,
        profile: assigns.runs[:profile],
        domain: assigns.runs[:domain],
        rows: rows
      )

    ~H"""
    <.login_menu
      :if={@rows != []}
      id={@id}
      name={@name}
      up={@up}
      class={@class}
      harness={@harness}
      profile={@profile}
      domain={@domain}
      rows={@rows}
    />
    """
  end

  # Each of `choices` with its domain, and whether it is the login `profile`.
  defp marked(choices, harness, profile, domains) do
    for choice <- choices do
      Map.merge(choice, %{
        domain: domains[{harness, choice.profile}],
        own?: Profiles.same_login?(harness, choice.profile, profile)
      })
    end
  end

  # One profile is worth a line only for the account it runs on.
  defp worth_listing?(profiles), do: length(profiles) > 1 or Enum.any?(profiles, & &1.account)

  # Each profile of the thread's harness it may run on, with the model a
  # move there takes: the thread's own when that profile's catalog has it,
  # else that profile's default.
  defp profile_choices(runs, pairs, headroom) do
    choices =
      for %{harness: harness, profile: profile} = pair <- pairs, harness == runs.harness do
        models = Models.models(harness, profile)

        model =
          if Profiles.same_login?(harness, profile, runs.profile) or runs.model in models,
            do: runs.model || List.first(models),
            else: List.first(models) || runs.model

        left = headroom && Map.get(headroom, profile)

        %{
          profile: profile,
          value: "#{harness}:#{profile}:#{model}",
          left: left,
          account: pair.account
        }
      end

    if headroom, do: Enum.sort_by(choices, &(&1.left || -1), :desc), else: choices
  end

  # Each other harness the host runs that the thread may run on: the
  # thread's profile when the rule allows it there, else that harness's
  # first allowed one, and the model a move there takes.
  defp other_harnesses(runs, pairs, enabled) do
    for harness <- Models.harnesses(),
        harness != runs.harness and harness in enabled,
        profile = other_profile(harness, runs, pairs),
        profile != nil do
      model = Models.default_model(harness)

      %{
        harness: harness,
        model: model,
        account: account_in(pairs, harness, profile),
        # The name already leads the row: "Claude Opus", not "Claude Claude Opus".
        words: String.replace_prefix(Models.label(model), Models.name(harness) <> " ", ""),
        value: "#{harness}:#{profile}:#{model}"
      }
    end
  end

  defp account_in(pairs, harness, profile),
    do: Enum.find_value(pairs, &({&1.harness, &1.profile} == {harness, profile} && &1.account))

  defp other_profile(harness, runs, pairs) do
    names = for %{harness: ^harness, profile: name} <- pairs, do: name
    Enum.find(names, &Profiles.same_login?(harness, &1, runs.profile)) || List.first(names)
  end

  # Another machine names the model of its thread itself.
  defp model_words(%{told: "" <> _ = words}), do: words
  defp model_words(%{model: nil, harness: harness}), do: harness_text(harness)

  defp model_words(%{model: model} = runs),
    do: Models.label(runs.harness, Map.get(runs, :profile), model)

  defp short_model_words(%{model: nil} = runs), do: model_words(runs)

  # The phone's room is short, so a versioned name keeps its family word:
  # "Opus" for Opus 5.5, "Sol" for GPT-6.2 Sol, "4 Neon" for Gemini 4 Neon.
  defp short_model_words(runs), do: runs |> model_words() |> short_words()

  defp short_words(words) do
    cond do
      match = Regex.run(~r/^(?:Claude )?([A-Z][a-z]+) \d+(?:\.\d+)?$/, words) -> List.last(match)
      match = Regex.run(~r/^GPT-[\d.]+[- ]([A-Za-z]+)$/, words) -> List.last(match)
      true -> String.replace(words, ~r/^(?:Claude |Gemini |Grok |GPT-)/, "")
    end
  end

  # The whole sentence the trigger's aria-label reads:
  # "Claude Opus 5.5, work, work".
  defp model_text(runs) do
    model =
      case runs.model do
        nil ->
          harness_text(runs.harness)

        _model ->
          words = model_words(runs)
          name = harness_text(runs.harness)
          if String.starts_with?(words, name <> " "), do: words, else: "#{name} #{words}"
      end

    domain = Map.get(runs, :domain)

    if profile_shown?(runs),
      do:
        Enum.join(
          [model, runs[:account] || runs.profile] ++ if(domain, do: [to_string(domain)], else: []),
          ", "
        ),
      else: model
  end

  @doc ~s(A model beside its harness's name or mark: "Opus 5.6", "GPT-6.3 Astra", "4.7" for Grok 4.7.)
  @spec model_alone(map()) :: String.t()
  def model_alone(run),
    do: String.replace_prefix(model_words(run), harness_text(run.harness) <> " ", "")

  @doc ~s(What answered a turn, in one name: "Claude Opus 5.6", "Codex GPT-6.3 Astra".)
  @spec answer_words(map()) :: String.t()
  def answer_words(%{model: nil} = run), do: harness_text(run.harness)
  def answer_words(run), do: harness_text(run.harness) <> " " <> model_alone(run)

  @doc """
  How a switch divider names where the thread moved: the model and, when
  it names them, the effort level, the service tier and Daybreak ("Opus 5.5 · High",
  "GPT-6.2 Sol · Medium · Fast"). One inside a session, which the program made, ends in
  "(rerouted)".
  """
  @spec switch_label(map()) :: String.t()
  def switch_label(run) do
    effort = run[:effort] && Models.effort_label(run.effort)

    daybreak = if run[:access_program], do: "Daybreak"

    words =
      [model_words(run), effort, tier_label(run), daybreak]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" · ")

    if run[:reroute?], do: words <> " (rerouted)", else: words
  end

  defp tier_label(%{service_tier: tier} = run) when is_binary(tier) do
    run.harness
    |> Models.tiers(run[:profile], run.model)
    |> Enum.find_value(String.capitalize(tier), &(&1.id == tier && &1.name))
  end

  defp tier_label(_run), do: nil

  @doc """
  The permission control (ontic.web.threads.req.permission_toggle): one
  `switch/1`, on for Run free and off for Ask me, whose label is part of
  the hit area, so a pick is one tap. It reads the live session's mode when
  one runs, so a session the floor narrowed to ask-first reads off, and else
  the definition's permission. A tap sends `pick_permission` with the other
  choice. `help` lays it out as Session info's phone row, with a line
  saying what the choice means.
  """
  attr :id, :string, required: true
  attr :thread, :map, required: true
  attr :mode, :atom, default: nil
  attr :help, :boolean, default: false
  attr :tight, :boolean, default: false, doc: "in a narrow header the switch stands alone"
  attr :class, :any, default: nil

  def permission_toggle(assigns) do
    assigns = assign(assigns, :on, run_free?(assigns.thread, assigns.mode))

    ~H"""
    <div
      class={[
        "flex items-center",
        if(@help, do: "justify-between gap-4", else: "shrink-0 gap-2"),
        @class
      ]}
      title={@tight && "Run free"}
    >
      <div class={["min-w-0", @tight && "@max-lg:sr-only"]}>
        <label
          for={@id}
          class={[
            "cursor-pointer text-meta font-semibold",
            if(@help, do: "text-ink", else: "text-ink-2")
          ]}
        >
          Run free
        </label>
        <p :if={@help} id={@id <> "-help"} class="text-caption text-graphite">
          {if @on,
            do: "Tools run without asking you. Slack and Jira posts still come to you as drafts.",
            else:
              "Tool calls wait for you to allow them. Ontic's own calls, and ones you allowed for this session, go ahead."}
        </p>
      </div>
      <.switch
        id={@id}
        on={@on}
        label="Run free"
        data-no-optimistic
        phx-click="pick_permission"
        phx-value-permission={if @on, do: "ask", else: "run_free"}
      />
    </div>
    """
  end

  # A thread of a retired machine is only read here.
  defp permission?(thread),
    do: !!thread.version and is_nil(Archive.machine(Map.get(thread, :record)))

  @doc """
  Whether a thread runs free: its live session's mode (gate-answered counts,
  since Ontic answers each request), else its definition's permission.
  """
  @spec run_free?(map(), atom() | nil) :: boolean()
  def run_free?(%{version: version}, mode),
    do: (mode || version.permission) in [:run_free, :gate_answered]

  @doc """
  A harness and profile pair as the picker draws it: the mark and name in
  the harness's color, then the profile with its domain mark and tint, then
  the account it is signed in with. The project page's New thread list draws
  the same.
  """
  attr :harness, :atom, required: true
  attr :profile, :string, required: true
  attr :domain, :atom, required: true
  attr :account, :string, default: nil

  def pair(assigns) do
    assigns = assign(assigns, :tag, Thread.pair_tag(assigns.harness, assigns.profile))

    ~H"""
    <span class={["flex min-w-0 items-center gap-x-2", @account && "flex-wrap"]}>
      <.harness_name harness={@harness} />
      <.profile_tag :if={@tag} profile={@tag} account={@account} domain={@domain} />
    </span>
    """
  end

  @doc """
  The folder a thread works in, under its title: the path cut short
  (`Ontic.Paths.condense/1`), whole on hover, and a click copies it whole.
  Copied shows for a moment as a tip under the path, which stays put.
  On a tight line the folder gives way before any name or tag beside it, and
  its parents before its own name. A folder that a link tells by its name alone
  has nothing to copy.
  """
  attr :id, :string, required: true
  attr :path, :string, required: true
  attr :class, :any, default: nil

  def folder(%{path: path} = assigns) when binary_part(path, 0, 1) != "/" do
    ~H"""
    <span
      id={@id}
      title={@path}
      class={["min-w-0 shrink-9999 truncate font-mono text-caption text-graphite", @class]}
    >
      {@path}
    </span>
    """
  end

  def folder(assigns) do
    {parents, name} = split_name(Ontic.Paths.condense(assigns.path))
    assigns = assign(assigns, parents: parents, name: name)

    ~H"""
    <button
      id={@id}
      type="button"
      data-copy={@path}
      title={@path}
      aria-label={"Copy folder " <> @path}
      class={[
        "relative flex min-w-0 shrink-9999 cursor-pointer rounded-xs font-mono text-caption leading-caption text-graphite hover:text-ink hover:underline",
        @class
      ]}
      phx-no-format
    ><span :if={@parents != ""} class="shrink-9999 truncate">{@parents}</span><span class="truncate">{@name}</span><span class="pointer-events-none absolute top-full left-0 mt-1 rounded-sm bg-safe-ink px-2 py-0.5 font-sans font-semibold whitespace-nowrap text-safe-canvas shadow-tip empty:hidden" data-copy-label aria-live="polite"></span></button>
    """
  end

  # "/srv/app" as {"/srv", "/app"}, and a home alone as {"", "~"}.
  defp split_name(path) do
    name = path |> String.split("/") |> List.last()
    name = if name == path, do: name, else: "/" <> name
    {String.replace_suffix(path, name, ""), name}
  end

  @doc """
  Session info's Folder row: the whole path, which wraps after its slashes,
  Copy, and an Open in editor picker. A linked thread's folder has no picker. VS Code opens it
  over SSH by `ssh`, the name this machine's own peers file has for that one, and without such a
  name there is no link. A folder told by its name alone has no Copy.
  """
  attr :path, :string, required: true
  attr :open_in_editor, :boolean, default: true
  attr :ssh, :string, default: nil, doc: "the SSH name of the linked machine that has the folder"

  def folder_row(assigns) do
    editors = if assigns.open_in_editor, do: Ontic.Host.Editors.available(), else: []
    preferred = if editors != [], do: Ontic.Host.Editors.preferred_editor() || List.first(editors)

    assigns = assign(assigns, editors: editors, preferred: preferred)

    ~H"""
    <dt class="text-graphite">Folder</dt>
    <dd id="session-info-folder" class="grid min-w-0 justify-items-start gap-1 text-ink">
      <code class="font-mono wrap-anywhere" phx-no-format><%= for part <- String.split(@path, ~r{(?<=/)}) do %>{part}<wbr /><% end %></code>
      <div
        :if={String.starts_with?(@path, "/")}
        class="-ml-2.5 flex flex-wrap items-center gap-x-1"
      >
        <.button
          id="session-info-folder-copy"
          intent={:tertiary}
          size="xs"
          type="button"
          data-copy={@path}
        >
          <.icon name="hero-document-duplicate-micro" class="size-3.5" />
          <span data-copy-label>Copy</span>
        </.button>
        <.button
          :if={@ssh}
          id="session-info-folder-vscode"
          intent={:tertiary}
          size="xs"
          href={vscode(@ssh, @path)}
          class="max-desk:hidden"
        >
          <.icon name="hero-arrow-top-right-on-square-micro" class="size-3.5" /> Open in VS Code
        </.button>
        <.menu
          :if={@open_in_editor && @editors != []}
          id="session-info-folder-open"
          label="Open folder in editor"
        >
          <:trigger
            label="Open folder in editor"
            chevron="hero-chevron-down-micro"
            class="inline-flex min-h-(--o-control-xs) items-center gap-1 rounded-md px-2 text-caption font-semibold text-graphite hover:bg-hover hover:text-ink max-desk:min-h-(--o-hit)"
          >
            <.icon name="hero-arrow-top-right-on-square-micro" class="size-3.5 text-icon" />
            <span>{if(@preferred, do: "Open in #{@preferred.label}", else: "Open")}</span>
          </:trigger>
          <:item
            :for={ed <- @editors}
            id={"session-info-editor-#{ed.id}"}
            icon={editor_icon(ed.kind)}
            checked={@preferred && @preferred.id == ed.id}
            on_pick={
              JS.push("open_in_editor",
                value: %{path: @path, editor: ed.id, remember: true}
              )
            }
          >
            {ed.label}
          </:item>
        </.menu>
      </div>
    </dd>
    """
  end

  @doc """
  The address at which VS Code opens `path` of the machine `ssh` names. It takes a path for a
  folder, unless a line and a column follow it, so a file opens at its start.
  """
  @spec vscode(String.t(), String.t(), :folder | :file) :: {:vscode, String.t()}
  def vscode(ssh, path, kind \\ :folder) do
    escape = &URI.encode(&1, fn char -> URI.char_unreserved?(char) or char in ~c"/@" end)
    place = escape.(path) <> if(kind == :file, do: ":1:1", else: "")
    {:vscode, "//vscode-remote/ssh-remote+" <> escape.(ssh) <> place}
  end

  defp editor_icon(:terminal), do: "hero-command-line-micro"
  defp editor_icon(:finder), do: "hero-folder-open-micro"
  defp editor_icon(_), do: "hero-code-bracket-micro"

  @doc """
  Session info: where the agent runs, the machine and the folder it works
  in (`folder_row/1`), the session with a link to its
  record, while it is live its MCP servers with Refresh
  (`SessionComponents.mcp_servers/1`), the skills it pins
  (`SessionComponents.skills/1`) and End session, the harness and profile
  picker, Refresh models, which reads the models the thread's Claude or
  Codex profile offers again (`Ontic.Harness.Models.Catalog.refresh/2`),
  and on the phone the Run free switch, in a `Surfaces.sheet/1` that
  #thread-info in the header toggles it, as More's row does: a popover under it on the desk, a
  sheet over the composer on the phone. The popover takes
  the layout-panel width and lays where it runs out as `runs_on` tags,
  which wrap, so nothing in it runs past its box.
  """
  attr :thread, :map, required: true
  attr :mode, :atom, default: nil, doc: "the live session's mode, nil with none"
  attr :session, :map, default: nil

  attr :instance, :string, default: nil, doc: "this machine's name"
  attr :cwd, :string, default: nil, doc: "the folder the thread works in, whole"

  attr :live, :boolean,
    default: true,
    doc: "whether the session runs, so End session has one to end"

  attr :presence, :atom, required: true, doc: "the header's presence, so the two agree"
  attr :pairs, :list, default: []
  attr :profile_domains, :map, default: %{}
  attr :mcp, :map, default: nil, doc: "the live session's MCP report, or nil"
  attr :missing, :list, default: [], doc: "pinned skills the harness did not load"
  attr :refreshing, :boolean, default: false

  attr :watches, :list,
    default: [],
    doc: "the thread's active watches, which ThreadLive loads only as Session info opens"

  attr :groups, :map,
    default: nil,
    doc: "the thread groups and the thread's own, or nil for a thread that joins none"

  attr :projects, :map,
    default: nil,
    doc: "the projects a thread can move to and its own, or nil for one that stays put"

  attr :whole_usage, :map,
    default: nil,
    doc: "the whole thread's usage once Whole thread was tapped (`Thread.whole_usage/1`)"

  attr :running_version, :integer, default: nil
  attr :tabs, :list, default: nil, doc: "the tabs of Logs (`Inspector.all/1`)"
  attr :phone_tabs, :map, default: nil, doc: "the phone's tab row (`ThreadPanel.phone_tabs/1`)"

  def session_info(assigns) do
    thread = assigns.thread

    assigns =
      assign(assigns,
        pins: (thread.version.skills || []) -- Launch.hidden_skills(),
        runs: Map.put_new(thread.runs, :effort, effort_of(thread)),
        worktree_name: worktree_name(thread),
        description:
          case thread.record do
            %{description: "" <> description} -> description
            _none -> nil
          end
      )

    ~H"""
    <.sheet
      id="session-info"
      close="close_info"
      keep="#thread-info, #usage-rings, #toolbar-rings"
      desk={:drawer}
      detents={[:large, :medium]}
      class="o-inspector"
      pad={false}
      width={:panel}
      role="dialog"
      aria-label="Session info"
    >
      <OnticWeb.ThreadPanel.phone_tabs
        :if={@phone_tabs}
        id="logs-panel-tabs"
        tab="logs"
        {@phone_tabs}
      />
      <OnticWeb.Inspector.tabs tab="context" close="close_info" only={@tabs} />
      <div class="grid min-h-0 min-w-0 content-start gap-3 overflow-y-auto px-4 pb-safe-sheet">
        <div class="-ml-2 flex items-center">
          <.button
            id="session-info-back"
            type="button"
            size="xs"
            intent={:tertiary}
            phx-click="inspect_tab"
            phx-value-tab="context"
          >
            <.icon name="hero-arrow-left-micro" class="size-3.5" /> Back to Context
          </.button>
        </div>
        <dl class="grid grid-cols-rows items-baseline gap-x-4 gap-y-2 text-meta">
          <dt :if={@description} class="text-graphite">About</dt>
          <dd :if={@description} id="session-info-description" class="min-w-0 text-pretty text-ink">
            {@description}
          </dd>
          <dt class="text-graphite">Runs on</dt>
          <dd id="session-info-runs" class="min-w-0 text-ink">
            <.runs_on {@runs} variant={:tags} id="session-info-runs-line" />
          </dd>
          <dt :if={@instance} class="text-graphite">Machine</dt>
          <dd :if={@instance} id="session-info-machine" class="min-w-0 text-ink wrap-anywhere">
            {@instance}
          </dd>
          <.folder_row :if={@cwd} path={@cwd} />
          <dt :if={@worktree_name} class="text-graphite">Worktree</dt>
          <dd :if={@worktree_name} id="session-info-worktree" class="min-w-0 text-ink">
            <OnticWeb.WorktreeComponents.badge name={@worktree_name} />
          </dd>
          <dt class="text-graphite">Session</dt>
          <dd id="session-info-state" class="min-w-0 text-ink">
            <%= if @session do %>
              {Presence.word(@presence)}. Started {Stamp.stamp(@session.started_at)}.
              <.link
                navigate={"/sessions/#{@session.id}"}
                id="session-info-record"
                class="font-semibold underline underline-offset-2"
              >
                Open session
              </.link>
              <%!-- A fresh session after a switch or an end it could not
                 resume opens with a handoff from the one before it
                 (ontic.runtime.session.req.handoff). --%>
              <span :if={@session.handoff_from_id} id="session-info-handoff" class="mt-1 block">
                Continued from the one before.
                <.link
                  navigate={"/sessions/#{@session.handoff_from_id}"}
                  id="session-info-handoff-link"
                  class="font-semibold underline underline-offset-2"
                >
                  Open previous session
                </.link>
              </span>
            <% else %>
              No live session. Your next message starts one.
            <% end %>
          </dd>
          <dt :if={@session && @session.plan_tool == false} class="text-graphite">Plan</dt>
          <dd
            :if={@session && @session.plan_tool == false}
            id="session-info-plan"
            class="min-w-0 text-ink"
          >
            Claude Code {@session.binary_version} has no step list on this model, so no plan shows here.
          </dd>
          <.session_usage
            :if={@session}
            words={usage_line(@session)}
            usage={@session.usage}
            continued?={continued?(@session)}
            whole={@whole_usage}
          />
          <dt class="col-span-full mt-1 text-graphite">Your MCP servers</dt>
          <dd class="col-span-full min-w-0">
            <.live_component
              module={OnticWeb.OwnServersSwitch}
              id="session-info-own-servers"
              chain={OnticWeb.OwnServersSwitch.chain(@thread)}
              harness={@runs[:harness]}
              thread?
              servers={if @live, do: @mcp}
            />
          </dd>
          <dt :if={@session && @live} class="text-graphite">MCP servers</dt>
          <dd :if={@session && @live} class="min-w-0 text-ink">
            <SessionComponents.mcp_servers
              id="session-info-mcp"
              status={@mcp}
              session_id={@session.id}
              harness={@thread.version.harness}
              refresh="refresh_mcp"
              refreshing={@refreshing}
            />
          </dd>
          <dt class="text-graphite">Skills</dt>
          <dd class="min-w-0">
            <SessionComponents.skills id="session-info-skills" pins={@pins} missing={@missing} />
          </dd>
          <dt :if={@projects} class="text-graphite">Project</dt>
          <dd :if={@projects} class="min-w-0">
            <.project_picker projects={@projects} />
          </dd>
          <dt :if={@groups} class="text-graphite">Group</dt>
          <dd :if={@groups} class="min-w-0">
            <.group_picker groups={@groups} />
          </dd>
          <dt :if={@thread.kind in [:chat, :worker]} class="text-graphite">Active timers</dt>
          <dd :if={@thread.kind in [:chat, :worker]} class="min-w-0">
            <.watches id="session-info-watches" watches={@watches} ask={Thread.the(@thread)} />
          </dd>
        </dl>
        <.permission_toggle
          :if={permission?(@thread)}
          id="permission-switch-phone"
          thread={@thread}
          mode={@mode}
          help
          class="desk:hidden"
        />
        <.find_phone />
        <.button
          :if={@thread.agent}
          id="artifacts-phone"
          type="button"
          size="sm"
          phx-click={JS.push("close_info") |> JS.push("open", target: "#artifacts-drawer")}
          class="desk:hidden"
        >
          Open Artifacts
        </.button>
        <.tuck_menu
          :if={tuck(@thread)}
          id="thread-snooze-phone"
          tuck={tuck(@thread)}
          class="desk:hidden"
        />
        <%!-- The row wraps inside the popover's width, so the picker and
           its buttons never push the card wider than its border. --%>
        <div
          :if={@pairs != [] || (@session && @live) || @thread.record}
          class="grid gap-2 desk:flex desk:flex-wrap desk:justify-end"
        >
          <.harness_picker
            :if={@pairs != []}
            id="harness-select-phone"
            pairs={@pairs}
            profile_domains={@profile_domains}
            thread={@thread}
            up
            class="desk:mr-auto"
          />
          <.button
            :if={@pairs != [] && @thread.version.harness in [:claude, :codex]}
            id="refresh-models"
            type="button"
            size="sm"
            intent={:tertiary}
            phx-click="refresh_models"
          >
            <.icon name="hero-arrow-path-micro" class="size-4" /> Refresh models
          </.button>
          <p
            :if={@running_version && @session && @session.status != :ended && @session.kind == :chat}
            id="session-version-notice"
            class="w-full text-meta text-ink"
          >
            Running version {@running_version}. Version {@thread.version.n} is saved.
          </p>
          <.button
            :if={@session && (@live || @session.status == :idle)}
            id="session-rotate"
            aria-label="Fresh session (keep memory)"
            type="button"
            size="sm"
            intent={:secondary}
            phx-click="rotate_session"
            phx-disable-with="Rotating"
          >
            Fresh session
          </.button>
          <.button
            :if={@thread.record && !@thread.record.archived_at}
            id="archive-thread"
            type="button"
            size="sm"
            intent={:secondary}
            phx-click="archive_thread"
          >
            Archive thread
          </.button>
          <.button
            :if={@thread.record && @thread.record.archived_at}
            id="unarchive-thread"
            type="button"
            size="sm"
            intent={:secondary}
            phx-click="unarchive_thread"
            phx-value-id={@thread.record.id}
          >
            Bring back thread
          </.button>
        </div>
        <div
          :if={@session && @live}
          id="session-info-danger"
          class="flex flex-wrap items-center justify-between gap-2 border-t border-line pt-3"
        >
          <span class="text-caption text-graphite">
            Ends the session and stops its timers and PR watches.
          </span>
          <.button
            id="end-session"
            type="button"
            size="sm"
            intent={:tertiary}
            phx-click="end_session"
          >
            End and stop timers
          </.button>
        </div>
      </div>
    </.sheet>
    """
  end

  @doc "The branch or the folder's name of the worktree `thread` works in, or nil."
  @spec worktree_name(map()) :: String.t() | nil
  def worktree_name(%{record: %{worktree_branch: "" <> branch}}), do: branch
  def worktree_name(%{record: %{worktree: "" <> dir}}), do: Path.basename(dir)
  def worktree_name(_thread), do: nil

  @doc "The usage of a session in Session info, with its parts and, on a tap, the whole thread's."
  attr :words, :string, required: true
  attr :usage, :map, required: true
  attr :continued?, :boolean, required: true
  attr :whole, :map, required: true

  def session_usage(assigns) do
    ~H"""
    <dt class="text-graphite">Usage</dt>
    <dd
      id="session-info-usage"
      class="grid min-w-0 justify-items-start gap-1 text-ink"
    >
      <span id="session-info-usage-line">{@words}</span>
      <span class="-ml-2.5 flex flex-wrap items-center gap-x-1">
        <.disclosure_button
          :if={breakdown?(@usage)}
          id="session-info-usage-toggle"
          controls="session-info-usage-breakdown"
          display="grid"
        />
        <.button
          :if={@continued? && !@whole}
          id="session-info-whole"
          type="button"
          intent={:tertiary}
          size="xs"
          phx-click="whole_usage"
        >
          Whole thread
        </.button>
      </span>
      <dl
        :if={breakdown?(@usage)}
        id="session-info-usage-breakdown"
        class="hidden grid-cols-rows gap-x-3 gap-y-0.5 tabular-nums"
      >
        <%= for {label, value} <- breakdown(@usage) do %>
          <dt class="text-graphite">{label}</dt>
          <dd class="text-ink">{value}</dd>
        <% end %>
      </dl>
      <span :if={@whole} id="session-info-whole-line">
        Whole thread, {sessions_words(@whole.sessions)}: {usage_line(@whole.usage)}
      </span>
    </dd>
    """
  end

  @doc ~s(A session's usage in words: "412k in, 38k out, $1.24 API price", or those for no usage yet.)
  @spec usage_line(map()) :: String.t()
  def usage_line(%Ontic.Sessions.Session{usage: usage} = session),
    do: with_cost(SessionComponents.usage(session), usage)

  def usage_line(usage), do: with_cost(SessionComponents.usage(usage), usage)

  defp with_cost(words, usage) do
    case SessionComponents.cost(usage) do
      nil -> words
      cost -> words <> ", " <> cost
    end
  end

  defp breakdown?(usage), do: is_map(usage) and usage != %{}

  defp breakdown(usage) do
    for {key, label} <- [
          {"input", "Uncached input"},
          {"cache_read", "Cache read"},
          {"cache_write", "Cache write"},
          {"output", "Output"},
          {"thinking", "Of which thinking"}
        ],
        key != "thinking" or is_number(usage[key]) do
      {label, SessionComponents.token_count(usage[key])}
    end
  end

  defp sessions_words(1), do: "1 session"
  defp sessions_words(n), do: "#{n} sessions"

  @doc "Whether `session` went on from an earlier one."
  @spec continued?(Ontic.Sessions.Session.t()) :: boolean()
  def continued?(session), do: session.handoff_from_id != nil or session.parent_session_id != nil

  @doc """
  The thread's project in Session info (ontic.web.threads.req.project_picker),
  #session-info-project: a menu of No project and each project with its
  glyph and domain tag, the thread's own checked. A pick sends
  attach_project with the project's id, empty for No project, which
  ThreadLive handles. An agent's own chat, a worker and a helper show none.
  """
  attr :projects, :map,
    required: true,
    doc: "projects (id, name and domain) and current, the thread's project id"

  def project_picker(assigns) do
    assigns =
      assign(
        assigns,
        :current,
        Enum.find(assigns.projects.projects, &(&1.id == assigns.projects.current))
      )

    ~H"""
    <.menu id="session-info-project" label="Project">
      <:trigger
        label={if(@current, do: "Project: " <> @current.name, else: "Project: none")}
        class="flex h-(--o-control) w-full min-w-0 items-center gap-2 rounded-md border border-edge bg-raised pr-2 pl-3 text-meta text-ink transition-colors duration-(--o-dur-fast) hover:bg-hover aria-expanded:bg-hover max-desk:h-(--o-hit)"
      >
        <Glyphs.kind_glyph kind={:project} class="size-4 shrink-0" />
        <span class="min-w-0 truncate">{if(@current, do: @current.name, else: "No project")}</span>
        <.domain_tag :if={@current && @current.domain} domain={@current.domain} class="shrink-0" />
      </:trigger>
      <:item
        id="session-info-project-none"
        checked={@projects.current == nil}
        on_pick={JS.push("attach_project", value: %{id: ""})}
      >
        <span class="min-w-0 truncate">No project</span>
      </:item>
      <:item
        :for={project <- @projects.projects}
        id={"session-info-project-" <> project.id}
        checked={project.id == @projects.current}
        on_pick={JS.push("attach_project", value: %{id: project.id})}
      >
        <Glyphs.kind_glyph kind={:project} class="size-4 shrink-0" />
        <span class="min-w-0 flex-1 truncate">{project.name}</span>
        <.domain_tag :if={project.domain} domain={project.domain} class="shrink-0" />
      </:item>
    </.menu>
    """
  end

  @doc """
  The thread's group in Session info (ontic.web.threads.req.group_picker),
  #session-info-group: a menu of the groups, the thread's own checked, then
  New group, which makes one named after the thread with it inside, and
  Remove from group while it sits in one. ThreadLive handles put_group,
  new_group and leave_group.
  """
  attr :groups, :map,
    required: true,
    doc: "groups (id and name) and current, the thread's group id"

  def group_picker(assigns) do
    assigns =
      assign(
        assigns,
        :current,
        Enum.find(assigns.groups.groups, &(&1.id == assigns.groups.current))
      )

    ~H"""
    <.menu id="session-info-group" label="Group">
      <:trigger
        label={if(@current, do: "Group: " <> @current.name, else: "Group: none")}
        class="flex h-(--o-control) w-full min-w-0 items-center gap-2 rounded-md border border-edge bg-raised pr-2 pl-3 text-meta text-ink transition-colors duration-(--o-dur-fast) hover:bg-hover aria-expanded:bg-hover max-desk:h-(--o-hit)"
      >
        <.icon name="hero-rectangle-group-mini" class="size-4 shrink-0 text-icon" />
        <span class="min-w-0 truncate">{if(@current, do: @current.name, else: "No group")}</span>
      </:trigger>
      <:item
        :for={group <- @groups.groups}
        id={"session-info-group-" <> group.id}
        checked={group.id == @groups.current}
        on_pick={JS.push("put_group", value: %{id: group.id})}
      >
        <span class="min-w-0 truncate">{group.name}</span>
      </:item>
      <:item id="session-info-group-new" icon="hero-plus-mini" on_pick="new_group">
        New group
      </:item>
      <:item
        :if={@current}
        id="session-info-group-leave"
        icon="hero-minus-mini"
        on_pick="leave_group"
      >
        Remove from group
      </:item>
    </.menu>
    """
  end

  @doc """
  A thread's active watches in Session info
  (ontic.web.threads.req.session_info_watches): each one's label, then
  when it runs and how many runs it has had, and what it waits for.
  """
  attr :id, :string, required: true
  attr :watches, :list, required: true
  attr :ask, :string, required: true, doc: "whom to ask for one, such as \"the Triage PM\""

  def watches(assigns) do
    ~H"""
    <div id={@id} class="grid min-w-0 gap-2">
      <p :if={@watches == []} class="text-ink">
        None. Ask {@ask} to check back on something.
      </p>
      <div :for={watch <- @watches} id={@id <> "-" <> watch.id} class="grid min-w-0 gap-0.5">
        <p class="min-w-0 font-semibold text-ink wrap-anywhere">{watch.label}</p>
        <p class="min-w-0 text-graphite">
          {OnticWeb.Components.ScheduleComponents.watch_when(watch)}
        </p>
        <p :if={watch.stop_condition} class="min-w-0 text-graphite wrap-anywhere">
          Until {watch.stop_condition}.
        </p>
      </div>
    </div>
    """
  end

  @doc """
  Reads the page before. Its words and width stay the same while it reads, and
  the spinner comes only when that takes long.
  """
  attr :busy, :boolean, required: true
  attr :disabled, :boolean, default: false

  def earlier_button(assigns) do
    ~H"""
    <.button
      id="show-earlier"
      type="button"
      intent={:secondary}
      class="relative"
      phx-click="show_earlier"
      disabled={@busy or @disabled}
      aria-busy={to_string(@busy)}
    >
      <span
        :if={@busy}
        class="o-loading-delayed absolute inset-y-0 right-full mr-2 flex items-center"
      >
        <.spinner size="sm" />
      </span>
      Show earlier
    </.button>
    """
  end

  @doc "Says that nothing comes before the first message on the page."
  def thread_start(assigns) do
    ~H"""
    <p id="thread-start" class="pt-1 pb-3 text-center text-caption text-graphite">Start of thread</p>
    """
  end

  @doc """
  Calm continuity divider at the top of a handed-off session (`handoff_from_id`),
  styled like switch dividers on `line` and `ink-2` with no box. Summarizes the
  world memory carried across sessions and opens the Inspector `Context` tab.
  """
  attr :session, :map, required: true
  attr :stats, :map, default: %{}

  def continuity_divider(assigns) do
    ~H"""
    <.carried
      :if={@session && @session.handoff_from_id}
      id={@session.id}
      from={@session.handoff_from_id}
      summary={continuity_summary(@stats)}
    />
    """
  end

  @doc "The divider's own row, also for a thread of a linked machine, which sends the words."
  attr :id, :string, required: true
  attr :from, :string, default: nil
  attr :summary, :string, required: true
  attr :memory?, :boolean, default: true, doc: "whether Context can be opened"

  def carried(assigns) do
    ~H"""
    <div
      id={"continuity-divider-" <> @id}
      data-continuity-from={@from}
      role="region"
      aria-label="Session continuity"
      class="flex items-center gap-2 py-2 text-graphite"
    >
      <span aria-hidden="true" class="h-px min-w-4 flex-1 bg-line"></span>
      <span class="flex min-w-0 flex-wrap items-center justify-center gap-x-1.5 gap-y-0.5 text-meta text-ink-2">
        <span id={"continuity-summary-" <> @id} class="min-w-0 truncate tabular-nums">
          {@summary}
        </span>
        <.button
          :if={@memory?}
          id={"continuity-view-memory-" <> @id}
          type="button"
          intent={:tertiary}
          size="xs"
          phx-click="inspect_tab"
          phx-value-tab="context"
        >
          View memory
        </.button>
      </span>
      <span aria-hidden="true" class="h-px min-w-4 flex-1 bg-line"></span>
    </div>
    """
  end

  @doc "What a fresh session took along, in words."
  @spec continuity_summary(map() | nil) :: String.t()
  def continuity_summary(stats) when is_map(stats) do
    facts = stat_int(stats, :facts)
    commitments = stat_int(stats, :commitments)
    watches = stat_int(stats, :watches) + stat_int(stats, :pr_watches)

    parts =
      [
        facts > 0 && "#{facts} #{if facts == 1, do: "fact", else: "facts"}",
        commitments > 0 &&
          "#{commitments} #{if commitments == 1, do: "commitment", else: "commitments"}",
        watches > 0 && "#{watches} #{if watches == 1, do: "watch", else: "watches"}"
      ]
      |> Enum.filter(&is_binary/1)

    case parts do
      [] -> "Continued with memory"
      list -> "Carried " <> Enum.join(list, " · ")
    end
  end

  def continuity_summary(_), do: "Continued with memory"

  defp stat_int(stats, key) do
    case Map.get(stats, key) || Map.get(stats, Atom.to_string(key)) do
      n when is_integer(n) and n > 0 -> n
      _ -> 0
    end
  end

  ## Entries

  @doc """
  What a row of `#entries` holds, for its `data-row`: app.css sets the gap
  between two rows by it. The server says it, since a rule that looks into
  rows with `:has()` restyles them all when one word of an answer arrives.
  """
  @spec row_kind(map()) :: String.t()
  def row_kind(%{type: :you}), do: "you"
  def row_kind(%{type: :agent, head?: true}), do: "agent-head"
  def row_kind(%{type: :agent}), do: "agent"
  def row_kind(%{type: type}) when type in [:day, :new], do: "divider"
  def row_kind(%{type: :switch}), do: "switch-divider"
  def row_kind(%{type: :thought}), do: "thought"
  def row_kind(_entry), do: "other"

  @doc """
  One entry of the thread's stream, by its type. `href` turns a call id
  into the link that opens its detail, and `selected` is the call open in
  the drawer. A run draws its evidence row: `evidence` turns a run id
  into the link that opens its drawer, or nil into the one that closes it,
  and `drawer` is the run whose drawer is open. `tickets` maps each ticket
  id the page knows to its board and title, or nil (`ticket_ref/1`).
  """

  attr :next_step, :boolean,
    default: false,
    doc: "whether the running turn takes a waiting message at its next step"

  attr :diff_available, :boolean, default: false
  attr :entry, :map, required: true
  attr :thread, :map, default: nil
  attr :facts, :map, default: %{}
  attr :tickets, :map, default: %{}
  attr :links, :map, default: nil
  attr :holds, :map, default: %{}
  attr :href, :any, default: nil
  attr :selected, :string, default: nil
  attr :evidence, :any, default: nil
  attr :ref_sheet, :string, default: nil
  attr :drawer, :string, default: nil
  attr :compact, :any, default: nil, doc: "a compaction id to the path that opens its summary"

  def entry(%{entry: %{type: :day}} = assigns) do
    ~H"""
    <div data-entry="divider" class="flex items-center gap-3 text-caption font-semibold text-graphite">
      <span class="h-px flex-1 bg-line"></span>
      <span>{@entry.label}</span>
      <span class="h-px flex-1 bg-line"></span>
    </div>
    """
  end

  # Where the thread moved to another harness, model or effort
  # (ontic.web.threads.req.switch_dividers): soft hairlines in the new
  # harness's color fade in toward its mark, the model and effort, and the
  # time it took over, as quiet history rather than a control. One that is
  # still to come has no time.
  def entry(%{entry: %{type: :switch} = entry} = assigns) do
    label = switch_label(entry)
    said = ["Switched to #{harness_text(entry.harness)}", label, entry.at && Stamp.at(entry.at)]

    assigns =
      assign(assigns,
        label: label,
        said: said |> Enum.filter(& &1) |> Enum.join(", "),
        stamp: entry.at && Stamp.stamp(entry.at)
      )

    ~H"""
    <div
      data-entry="switch-divider"
      data-harness={@entry.harness}
      data-label={@label}
      data-stamp={@stamp}
      role="separator"
      aria-label={@said}
      class={["flex items-center gap-2", harness_color(@entry.harness)]}
    >
      <span aria-hidden="true" class="o-switch-line h-px min-w-4 flex-1"></span>
      <span class="flex min-w-0 items-center gap-1.5 text-meta">
        <.harness_mark harness={@entry.harness} />
        <span class="min-w-0 truncate font-semibold text-ink-2">{@label}</span>
        <.profile_tag
          :if={@entry[:profile] && @entry.harness != :antigravity}
          profile={@entry.profile}
          class="shrink-0"
        />
        <span :if={@stamp} aria-hidden="true" class="text-graphite">·</span>
        <span :if={@stamp} class="shrink-0 text-graphite tabular-nums">{@stamp}</span>
      </span>
      <span aria-hidden="true" class="o-switch-line h-px min-w-4 flex-1 -scale-x-100"></span>
    </div>
    """
  end

  # Where the harness compacted the context
  # (ontic.web.threads.req.compact_divider): the switch divider's shape in
  # graphite, since nothing about the harness changed, with the tokens
  # before and after and the time. With a summary to read, the words are a
  # button that opens it in a drawer; without one, the divider is history.
  def entry(%{entry: %{type: :compact}} = assigns) do
    entry = assigns.entry
    summary = entry.summary? && assigns.compact && assigns.compact.(entry.compact_id)

    assigns =
      assign(assigns,
        summary: summary,
        counts: compact_counts(entry),
        label: compact_label(entry)
      )

    ~H"""
    <div
      data-entry="compact-divider"
      data-compact={@entry.compact_id}
      role={if(!@summary, do: "separator")}
      aria-label={if(!@summary, do: @label)}
      class="flex items-center gap-2 text-graphite"
    >
      <span aria-hidden="true" class="o-switch-line h-px min-w-4 flex-1"></span>
      <%= if @summary do %>
        <.button
          id={"compact-open-" <> @entry.compact_id}
          patch={@summary}
          intent={:tertiary}
          size="xs"
          aria-label={"#{@label}. Read the summary"}
          class="o-ghost min-w-0 shrink!"
        >
          <.compact_words entry={@entry} counts={@counts} />
          <.icon name="hero-chevron-right-micro" class="size-3.5 shrink-0 text-icon" />
        </.button>
      <% else %>
        <span class="flex min-w-0 items-center gap-1.5 text-meta">
          <.compact_words entry={@entry} counts={@counts} />
        </span>
      <% end %>
      <span aria-hidden="true" class="o-switch-line h-px min-w-4 flex-1 -scale-x-100"></span>
    </div>
    """
  end

  def entry(%{entry: %{type: :new}} = assigns) do
    ~H"""
    <div data-entry="divider" class="flex items-center gap-3 text-meta font-semibold text-graphite">
      <span>New since {Stamp.stamp(@entry.from)}</span>
      <span class="h-px flex-1 bg-line"></span>
    </div>
    """
  end

  def entry(%{entry: %{type: :you}} = assigns) do
    asked = Asked.split(assigns.entry.text)

    assigns =
      assign(assigns,
        asked: asked,
        brief: Ontic.Diagnose.fold(assigns.entry.text),
        context: assigns.entry[:annotation],
        prose:
          tight(assigns.entry[:prose] || if(asked, do: asked.question, else: assigns.entry.text))
      )

    ~H"""
    <div
      data-entry="you"
      data-stamp={!@entry.queued && @entry.at && Stamp.stamp(@entry.at)}
      class="flex flex-col items-end gap-1"
      data-queued={@entry.queued && "true"}
    >
      <%!-- A failure's brief is the agent's input: folded to what failed and the error --%>
      <details
        :if={@brief}
        id={@entry.id <> "-brief"}
        data-brief
        phx-mounted={JS.ignore_attributes(["open"])}
        class={[
          "group/brief grid max-w-(--o-layout-bubble) rounded-bubble rounded-br-tail bg-bubble px-4 py-2.5 text-on-bubble",
          @entry.queued && "opacity-70"
        ]}
      >
        <summary class="grid cursor-pointer list-none gap-1 [&::-webkit-details-marker]:hidden">
          <span class="flex items-start gap-1.5 text-body-sm font-semibold wrap-anywhere">
            <.icon name="hero-magnifying-glass-mini" class="mt-0.5 size-4 shrink-0" />
            <span id={@entry.id <> "-brief-what"} data-bubble class="min-w-0">
              Failure: {@brief.what}
            </span>
          </span>
          <span
            id={@entry.id <> "-brief-error"}
            class="line-clamp-2 text-body-sm wrap-anywhere group-open/brief:hidden"
          >
            {@brief.error}
          </span>
          <span class="inline-flex min-h-(--o-control-xs) items-center gap-1 text-meta font-semibold underline underline-offset-2 max-desk:min-h-(--o-hit)">
            <.icon
              name="hero-chevron-right-micro"
              class="size-3.5 transition-transform duration-(--o-dur-quick) group-open/brief:rotate-90"
            />
            <span class="group-open/brief:hidden">Show brief</span>
            <span class="hidden group-open/brief:inline">Hide brief</span>
          </span>
        </summary>
        <p
          id={@entry.id <> "-brief-text"}
          phx-no-format
          class="mt-1.5 text-body-sm whitespace-pre-wrap wrap-anywhere"
        >{@entry.text}</p>
      </details>
      <p
        :if={!@brief && @prose != ""}
        data-bubble
        phx-no-format
        class={[
          "max-w-(--o-layout-bubble) rounded-bubble rounded-br-tail bg-bubble px-4 py-2.5 text-prose whitespace-pre-wrap text-on-bubble wrap-anywhere",
          @entry.queued && "opacity-70"
        ]}
      >{@prose}</p>
      <.asked_about :if={@asked} id={@entry.id <> "-about"} asked={@asked} />
      <.image_list id={@entry.id <> "-images"} images={@entry[:attachments] || []} align_end />
      <.disclosure_button
        :if={@context}
        id={@entry.id <> "-context-toggle"}
        controls={@entry.id <> "-context"}
        show="Show annotation details"
        hide="Hide annotation details"
      />
      <p
        :if={@context}
        id={@entry.id <> "-context"}
        data-annotation
        phx-no-format
        class="hidden max-w-(--o-layout-bubble) rounded-md bg-well px-3 py-2 text-meta whitespace-pre-wrap text-graphite wrap-anywhere"
      >{@context}</p>
      <.button
        :if={@entry[:clipped]}
        id={@entry.id <> "-show"}
        type="button"
        intent={:tertiary}
        phx-click="show_prompt"
        phx-value-id={@entry.id}
        data-show-all
      >
        Show all
      </.button>
      <p class="flex flex-wrap items-center justify-end gap-x-2 text-caption text-graphite tabular-nums">
        <span :if={@entry[:from]} data-from>From {@entry.from}</span>
        <span :if={@entry.queued} class="inline-flex items-center gap-1 font-semibold text-ink-2">
          <.icon name={Ontic.Icons.of(:queued)} class="size-3.5" />
          {@entry[:kept] || reads(@entry, @next_step)}
        </span>
        <span :if={@entry.queued} class="inline-flex flex-wrap items-center justify-end gap-2">
          <.button
            :if={!@entry[:kept]}
            type="button"
            id={"send-now-" <> @entry.message_id}
            intent={:tertiary}
            size="xs"
            phx-click="send_now"
            phx-value-message_id={@entry.message_id}
          >
            Stop and send
          </.button>
          <.button
            type="button"
            id={"cancel-queued-" <> @entry.message_id}
            intent={:tertiary}
            size="xs"
            phx-click="cancel_queued"
            phx-value-message_id={@entry.message_id}
          >
            Cancel
          </.button>
          <.button
            :if={@entry[:behind]}
            type="button"
            id={"cancel-before-" <> @entry.message_id}
            intent={:tertiary}
            size="xs"
            phx-click="cancel_queued"
            phx-value-message_id={@entry.behind}
          >
            Cancel the one before
          </.button>
        </span>
        <span :if={!@entry.queued && @entry.at}>{Stamp.stamp(@entry.at)}</span>
        <span :if={!@entry.queued && @entry[:read_at]} data-read>
          Read {Stamp.clock(@entry.read_at)}
        </span>
      </p>
    </div>
    """
  end

  def entry(%{entry: %{type: :sent}} = assigns) do
    %{sender: sender, text: text} = assigns.entry

    command =
      if is_nil(sender.via) and Ontic.Runtime.Inbox.command?(text),
        do: List.first(String.split(text))

    preview = if sender.by == :system, do: text |> String.split("\n", parts: 2) |> hd()
    assigns = assign(assigns, command: command, preview: preview)

    ~H"""
    <details
      id={@entry.id <> "-fold"}
      data-entry="sent"
      data-turn={agent_turn?(@entry)}
      data-sender={@entry.sender.by}
      data-author={if @entry.sender.by == :peer, do: @entry.sender.name, else: "Ontic"}
      data-stamp={@entry.at && Stamp.stamp(@entry.at)}
      phx-mounted={JS.ignore_attributes(["open"])}
      class="group/sent min-w-0"
    >
      <summary
        title={@entry.at && Stamp.stamp(@entry.at)}
        class="flex min-h-(--o-hit) cursor-pointer list-none items-center gap-2 rounded-md text-meta text-graphite hover:bg-hover desk:min-h-(--o-control-sm) [&::-webkit-details-marker]:hidden"
      >
        <.who actor={@entry.mark}>
          <%= if @entry.sender.by == :peer do %>
            <span class="min-w-0 wrap-anywhere" phx-no-format>From <span class="font-semibold text-ink">{@entry.sender.name}</span><span :if={@entry.sender[:instance]}> on <.instance_tag id={@entry.id <> "-instance"} name={@entry.sender.instance} class="align-middle" /></span><span :if={@command}>: <code>{@command}</code></span></span>
          <% else %>
            <span class="font-semibold text-ink">Ontic</span>
            <span :if={@preview != ""} class="line-clamp-1 min-w-0 wrap-anywhere">{@preview}</span>
          <% end %>
        </.who>
        <span :if={@entry.at} class="sr-only">{Stamp.stamp(@entry.at)}</span>
        <.icon
          name="hero-chevron-right-micro"
          class="ml-auto size-4 shrink-0 text-icon group-open/sent:rotate-90"
        />
      </summary>
      <div class="grid justify-items-start gap-(--o-gap-item) pt-(--o-gap-item)">
        <.button
          :if={@entry.sender.by == :peer and is_binary(@entry.sender[:session_id])}
          class="-ml-2.5"
          size="xs"
          intent={:tertiary}
          {sender_link(@entry.sender)}
        >
          Open thread
        </.button>
        <time :if={@entry.at} class="text-meta text-graphite tabular-nums">
          {Stamp.stamp(@entry.at)}
        </time>
        <p
          data-sent-body
          phx-no-format
          class={[
            "max-w-(--o-measure) whitespace-pre-wrap text-ink wrap-anywhere",
            if(@command, do: "font-mono text-code", else: "text-body")
          ]}
        >{@entry.text}</p>
      </div>
    </details>
    <OnticWeb.Components.PrComponents.inline_receipt
      :if={@entry[:pr_receipt] && (!@thread || @thread.kind != :worker)}
      id={@entry.id <> "-pr-receipt"}
      group={@entry.pr_receipt}
      show_header={true}
    />
    """
  end

  def entry(%{entry: %{type: :thought}} = assigns) do
    preview =
      if assigns.entry.live? and is_binary(assigns.entry.text) do
        assigns.entry.text
        |> String.split("\n", trim: true)
        |> List.last()
        |> then(&(&1 && String.trim(&1)))
      end

    assigns = assign(assigns, :preview, preview)

    ~H"""
    <.thought_line id={@entry.id} live?={@entry.live?} preview={@preview} text={@entry.text} />
    """
  end

  # What the model made up after its reply: one line that opens, plain text only,
  # so no link or chip stands for something nobody said.
  def entry(%{entry: %{type: :made_up}} = assigns) do
    ~H"""
    <div id={@entry.id} data-entry="made-up" class="min-w-0">
      <.disclosure_button
        id={@entry.id <> "-toggle"}
        controls={@entry.id <> "-body"}
        class="group min-h-(--o-hit) max-w-full gap-1.5 text-graphite"
      >
        <.icon
          name="hero-chevron-right-micro"
          class="size-4 shrink-0 text-icon group-aria-expanded:rotate-90"
        />
        <span class="min-w-0 truncate">Messages the model made up</span>
      </.disclosure_button>
      <div
        id={@entry.id <> "-body"}
        class="hidden max-h-64 overflow-y-auto pb-3 text-meta wrap-anywhere text-graphite"
      >
        <span class="whitespace-pre-wrap">{@entry.text || "Still writing."}</span>
      </div>
    </div>
    """
  end

  def entry(%{entry: %{type: :agent, render_blocks: true}} = assigns) do
    ~H"""
    <.live_component
      module={__MODULE__}
      id={@entry.id}
      message={@entry}
      thread={@thread}
      facts={@facts}
      tickets={@tickets}
      links={@links}
      ref_sheet={@ref_sheet}
    />
    """
  end

  def entry(%{entry: %{type: :agent}} = assigns) do
    ~H"""
    <%!-- The article and its head line carry ids, so each release patches
         the message in place: an element LiveView cannot match by id is
         replaced, and the prose under it would be moved and fade in again
         (ontic.web.threads.req.paced_page). --%>
    <article id={@entry.id} data-entry="agent" data-head={@entry[:head?]} class="min-w-0">
      <.agent_head
        :if={@entry[:head?] || @entry[:reply_run]}
        id={@entry.id <> "-head"}
        thread={@thread}
        at={@entry.at}
        answer={@entry[:answer]}
        reply={@entry.id}
        run={@entry[:reply_run]}
      />
      <.message_text
        text={@entry.text}
        parts={@entry[:parts]}
        facts={@facts}
        tickets={@tickets}
        links={@links}
        id={@entry.id}
        open={!Map.get(@entry, :done, true)}
        streaming={@entry[:streaming] == true}
        evidence={:row}
        ref_sheet={@ref_sheet}
      />
    </article>
    """
  end

  # A finished turn's run, under its last message: the failure nothing came
  # after and one evidence row naming what the turn holds. A turn that
  # wrote nothing heads it with the
  # agent's name. A run that arrived live fades in (data-fresh) over
  # dur-block-in, so nothing above it moves (ontic.web.threads.req.evidence_fold).
  def entry(%{entry: %{type: :run}} = assigns) do
    run = assigns.entry
    folded = Entries.visible_calls(run)

    assigns =
      assign(assigns,
        tally:
          Entries.tally(run) || (receipt?(run[:receipt]) && %{refs: 0, commands: 0, facts: 0}),
        diff_stats: turn_diff_stats(run),
        tests: turn_tests(run),
        questions: run[:questions] || 0,
        sent: Enum.filter(folded, &Map.has_key?(&1, :recipient_id)),
        pinned: run.pinned && Enum.find(folded, &(&1.call_id == run.pinned)),
        open: assigns.drawer == run.id
      )

    ~H"""
    <div
      data-entry="run"
      data-head={@entry.head?}
      data-bare={
        !@tally && !@diff_stats && !@tests && @questions == 0 && !@pinned && @sent == [] &&
          !@entry.head? && !@entry[:command] && "true"
      }
      data-fresh={@entry[:fresh] && "true"}
      class="grid min-w-0 grid-cols-1"
    >
      <.agent_head :if={@entry.head?} thread={@thread} at={@entry.at} answer={@entry[:answer]} />
      <.call_line :for={call <- @sent} call={call} />
      <.call_line :if={@pinned} call={@pinned} href={@href} selected={@selected} pinned />
      <div
        :if={(@tally && @evidence) || @diff_stats || @tests || @questions > 0}
        class="flex min-w-0 max-w-(--o-measure) flex-wrap items-center gap-x-3 gap-y-0.5 [[data-activity=zen]_&]:hidden"
      >
        <.evidence_row
          :if={@tally && @evidence}
          id={@entry.id <> "-evidence"}
          tally={@tally}
          receipt={@entry[:receipt]}
          command={@entry[:command]}
          open={@open}
          href={@evidence.(if(@open, do: nil, else: @entry.id))}
          reopen={@open && @evidence.(@entry.id)}
        />
        <.turn_outcome
          id={@entry.id}
          tests={@tests}
          questions={@questions}
          stats={@diff_stats}
          diff={@diff_available}
        />
      </div>
      <p
        :if={@entry[:command] && !(@tally && @evidence)}
        id={@entry.id <> "-command"}
        data-command={@entry.command}
        class="flex min-w-0 items-center gap-2 text-body-sm text-graphite"
      >
        <.icon name="hero-command-line-micro" class="size-4 shrink-0 text-icon" />
        <span class="min-w-0 truncate">Ran /{@entry.command}</span>
      </p>
      <OnticWeb.Components.PrComponents.inline_receipt
        :for={
          group <- if(@thread && @thread.kind == :worker, do: [], else: @entry[:pr_receipts] || [])
        }
        id={@entry.id <> "-pr-" <> group.id}
        group={group}
      />
    </div>
    """
  end

  def entry(%{entry: %{type: :part}} = assigns) do
    ~H"""
    <div data-entry="part" data-head={@entry.head?} class="grid min-w-0 grid-cols-1">
      <.agent_head
        :if={@entry.head?}
        id={@entry.id <> "-head"}
        thread={@thread}
        at={@entry.at}
        answer={@entry[:answer]}
      />
      <OnticWeb.PartComponents.part entry={@entry} />
    </div>
    """
  end

  # The files a thread.show_file call showed, right where it ran
  # (shown_files/1). A turn that opens with it takes the agent's head line.
  def entry(%{entry: %{type: :images}} = assigns) do
    ~H"""
    <div data-entry="images" data-head={@entry.head?} class="grid min-w-0 grid-cols-1">
      <.agent_head
        :if={@entry.head?}
        id={@entry.id <> "-head"}
        thread={@thread}
        at={@entry.at}
        answer={@entry[:answer]}
      />
      <.shown_images entry={@entry} />
    </div>
    """
  end

  def entry(%{entry: %{type: :terminal}} = assigns) do
    ~H"""
    <div data-entry="terminal" data-head={@entry.head?} class="grid min-w-0 grid-cols-1">
      <.agent_head
        :if={@entry.head?}
        id={@entry.id <> "-head"}
        thread={@thread}
        at={@entry.at}
        answer={@entry[:answer]}
      />
      <OnticWeb.TerminalComponents.opened_row
        id={@entry.id <> "-open"}
        terminal={@entry.terminal}
        by={@entry[:answer][:name] || @thread.name}
      />
    </div>
    """
  end

  def entry(%{entry: %{type: :files}} = assigns) do
    ~H"""
    <div data-entry="files" data-head={@entry.head?} class="grid min-w-0 grid-cols-1">
      <.agent_head
        :if={@entry.head?}
        id={@entry.id <> "-head"}
        thread={@thread}
        at={@entry.at}
        answer={@entry[:answer]}
      />
      <.shown_files entry={@entry} panel />
    </div>
    """
  end

  # A line that is a failure, such as a session that stopped with no end
  # recorded, reads in stuck-ink with Diagnose (Controls.failure/1).
  def entry(%{entry: %{type: :system, failure: %{}}} = assigns) do
    ~H"""
    <div data-entry="system">
      <.failure id={"failure-" <> @entry.id} failure={@entry.failure}>{@entry.text}</.failure>
    </div>
    """
  end

  def entry(%{entry: %{type: :system, hand_off?: true}} = assigns) do
    ~H"""
    <div data-entry="system" class="flex items-start gap-2 text-meta text-graphite">
      <.icon
        name="hero-information-circle-micro"
        class="mt-0.5 size-4 shrink-0 text-icon"
      />
      <div class="grid min-w-0 justify-items-start gap-(--o-gap-item)">
        <span data-system-body class="min-w-0 wrap-anywhere">{@entry.text}</span>
        <.button id={@entry.id <> "-hand-off"} intent={:secondary} size="sm" phx-click="hand_off">
          Hand off to a fresh session
        </.button>
      </div>
    </div>
    """
  end

  def entry(%{entry: %{type: :system}} = assigns) do
    ~H"""
    <p
      data-entry="system"
      class="flex items-start gap-2 text-meta text-graphite"
      data-tone={@entry[:tone]}
    >
      <.icon
        name={@entry[:icon] || "hero-information-circle-micro"}
        class="mt-0.5 size-4 shrink-0 text-icon"
      />
      <span data-system-body class="min-w-0 wrap-anywhere">
        {@entry.text}
        <.link
          :if={@entry[:open]}
          patch={@entry.open}
          class="font-semibold text-ink underline underline-offset-2"
        >
          {if @entry[:council_id], do: "Open Council Room", else: "Open its thread"}
        </.link>
      </span>
    </p>
    """
  end

  def entry(%{entry: %{type: type}} = assigns) when type in [:ask, :question, :hold, :ended] do
    ~H"""
    <div data-entry="object">
      <OnticWeb.ObjectComponents.object
        :if={@entry.type == :ended}
        entry={@entry}
        thread={@thread}
      />
      <OnticWeb.ObjectComponents.object_marker
        :if={@entry.type != :ended}
        brief={OnticWeb.ObjectComponents.brief(@entry)}
      />
    </div>
    """
  end

  @doc """
  A helper's end in its parent's thread, here or on a linked machine: what happened and a link to
  the helper's own thread. A council's has its room.
  """
  attr :entry, :map, required: true

  def helper_line(assigns) do
    ~H"""
    <p
      id={"line-" <> @entry.id}
      data-entry="system"
      data-helper={@entry.outcome}
      data-author={if @entry.outcome == :council, do: "Council", else: "Helper"}
      data-stamp={Stamp.stamp(@entry.at)}
      data-preview={
        if @entry.outcome == :council,
          do: String.replace_prefix(@entry.text, "Council on ", ""),
          else: @entry.text
      }
      class="flex items-start gap-2 text-meta text-graphite"
    >
      <.who actor={@entry.mark} />
      <span class="min-w-0 wrap-anywhere">
        <.harness_mark :if={@entry[:harness]} harness={@entry.harness} class="mr-1 inline size-3.5" />
        {@entry.text}
        <.link
          :if={@entry.href}
          patch={@entry.href}
          class="font-semibold text-ink underline underline-offset-2"
        >
          {if @entry.outcome == :council, do: "Open Council Room", else: "Open its thread"}
        </.link>
      </span>
    </p>
    """
  end

  @doc "Whether the entry is an agent's own message, which the turn spine can mark."
  @spec agent_turn?(map()) :: boolean()
  def agent_turn?(%{type: :sent, sender: sender}),
    do: Ontic.Sessions.Turn.agent?(sender[:by], sender[:via])

  def agent_turn?(_entry), do: false

  @doc "What the owner typed or spoke, with several empty lines in a row drawn as one."
  @spec tight(String.t()) :: String.t()
  def tight(text), do: String.replace(text, ~r/\n(?:[ \t\r]*\n){2,}/, "\n\n")

  @doc """
  How a chip in prose reads: its outside source and day ("Slack
  #support-triage, Dec 4"), else the agent that asserted it and the day, else
  its value cut at 28 characters.
  """
  @spec prose_label(map() | nil) :: String.t() | nil
  # Another machine's fact, whose source opens nothing here, reads its value, or all of its
  # words from an older Ontic.
  def prose_label(%{value: "" <> _ = value, text: _}), do: short_value(value)
  def prose_label(%{text: text}), do: text
  def prose_label(%{source: %{label: label, at: %DateTime{} = at}}), do: "#{label}, #{day(at)}"
  def prose_label(%{agent: agent, at: at}) when is_binary(agent), do: "#{agent}, #{day(at)}"

  def prose_label(%{fact: fact}) when is_map(fact), do: fact |> fact_value() |> short_value()
  def prose_label(_fact), do: nil

  defp short_value(value),
    do: if(String.length(value) > 28, do: String.slice(value, 0, 27) <> "…", else: value)

  defp day(%DateTime{} = at), do: Calendar.strftime(Ontic.Stamp.local(at), "%b %-d")
  defp day(%NaiveDateTime{} = at), do: Calendar.strftime(Ontic.Stamp.local(at), "%b %-d")
  defp day(_at), do: ""

  @doc """
  What a question from the ask window was about, in one quiet line under it. The line opens
  what Ontic sent the agent along with the question.
  """
  attr :id, :string, required: true
  attr :asked, Asked, required: true

  def asked_about(assigns) do
    ~H"""
    <.disclosure_button
      id={@id <> "-toggle"}
      controls={@id}
      class="group max-w-full min-w-0"
    >
      <.icon
        name="hero-chevron-right-micro"
        class="size-3.5 shrink-0 text-icon group-aria-expanded:rotate-90"
      />
      <span class="min-w-0 truncate font-regular text-graphite">
        <span data-asked-about>{@asked.about}</span>{shows(@asked)}
      </span>
    </.disclosure_button>
    <p
      id={@id}
      data-asked
      phx-no-format
      class="hidden max-w-(--o-layout-bubble) rounded-md bg-well px-3 py-2 text-meta whitespace-pre-wrap text-graphite wrap-anywhere"
    >{@asked.rest}</p>
    """
  end

  defp shows(%Asked{shows: :row}), do: ", with what its row shows"
  defp shows(%Asked{shows: :inside}), do: ", with the text in view"
  defp shows(%Asked{shows: :page}), do: ", with its rows"
  defp shows(%Asked{shows: nil}), do: nil

  @doc "Images below a prompt or at the place where an agent showed them."
  attr :entry, :map, required: true

  def shown_images(assigns) do
    ~H"""
    <figure class="grid min-w-0 gap-(--o-gap-block-phone) desk:gap-(--o-gap-block)">
      <figcaption :if={@entry[:caption] not in [nil, ""]} class="text-body-sm text-ink wrap-anywhere">
        {@entry.caption}
      </figcaption>
      <.image_list id={@entry.id <> "-images"} images={@entry.images} />
    </figure>
    """
  end

  attr :id, :string, required: true
  attr :images, :list, required: true

  attr :align_end, :boolean, default: false

  def image_list(assigns) do
    {raster_pos, raster_count} = raster_positions(assigns.images)
    assigns = assign(assigns, raster_pos: raster_pos, raster_count: raster_count)

    ~H"""
    <div
      :if={@images != []}
      id={@id}
      data-image-gallery
      class={["flex w-full min-w-0 flex-wrap items-start gap-2", @align_end && "justify-end"]}
    >
      <.image_thumbnail
        :for={{image, n} <- Enum.with_index(@images)}
        id={"#{@id}-#{n}"}
        image={image}
        label={About.picture_name(image.name, n + 1, length(@images))}
        gallery_index={Map.get(@raster_pos, n, 0)}
        gallery_count={@raster_count}
      />
    </div>
    """
  end

  defp raster_image?(%{mime: "image/svg+xml"}), do: false
  defp raster_image?(%{mime: "image/" <> _}), do: true
  defp raster_image?(_other), do: false

  defp raster_positions(images) do
    raster =
      images
      |> Enum.with_index()
      |> Enum.filter(fn {image, _n} -> raster_image?(image) end)

    pos =
      raster
      |> Enum.with_index()
      |> Map.new(fn {{_image, n}, index} -> {n, index} end)

    {pos, length(raster)}
  end

  attr :id, :string, required: true
  attr :image, :map, required: true
  attr :draft, :boolean, default: false
  attr :label, :string, default: nil, doc: "what it reads as, when that is not its file name"
  attr :gallery_index, :integer, default: 0
  attr :gallery_count, :integer, default: 1

  defp image_thumbnail(%{image: %{mime: "image/svg+xml"}} = assigns) do
    ~H"""
    <.button
      href={Ontic.Attachments.href(@image)}
      download={@image.name}
      size="sm"
      class="min-w-0 max-w-full"
    >
      <.icon name="hero-arrow-down-tray" class="size-4 shrink-0" />
      <span class="truncate">Download {@image.name}</span>
    </.button>
    """
  end

  defp image_thumbnail(%{image: %{mime: "image/" <> _}} = assigns) do
    %{width: width, height: height} = assigns.image
    scale = min(1, 512 / max(width, height))

    assigns =
      assign(assigns,
        id: "lightbox-" <> Base.url_encode64(assigns.id, padding: false),
        url: Ontic.Attachments.href(assigns.image),
        label: assigns.label || assigns.image.name,
        linked: Map.get(assigns.image, :instance),
        width: max(1, round(width * scale)),
        height: max(1, round(height * scale))
      )

    ~H"""
    <div
      class={if @draft, do: "size-12 shrink-0", else: "o-picture min-w-0"}
      style={!@draft && "--w: #{@width}px; --ratio: #{@width / @height}"}
    >
      <.image_button {assigns} />
      <.sheet
        id={@id}
        desk={:drawer}
        role="dialog"
        aria-modal="true"
        aria-label={@label}
        trigger={"#" <> @id <> "-open"}
        focus={"#" <> @id <> "-close"}
        pad={false}
        class="max-h-dvh gap-2 overscroll-x-contain px-4 pb-safe-sheet desk:p-4 desk:inset-0! desk:m-auto desk:h-fit desk:w-fit! desk:max-w-full desk:rounded-xl"
      >
        <div class="flex shrink-0 flex-wrap items-center gap-x-2 gap-y-1 desk:flex-nowrap">
          <p id={@id <> "-label"} class="min-w-0 flex-1 truncate text-body-sm font-semibold">
            {@label}
          </p>
          <.button id={@id <> "-reset"} type="button" size="sm" intent={:tertiary} hidden>
            Reset
          </.button>
          <.image_actions id={@id} src={@url} name={@image.name} />
          <div
            id={@id <> "-nav"}
            hidden={@gallery_count <= 1}
            class="flex shrink-0 items-center gap-1 max-desk:order-last max-desk:basis-full max-desk:justify-center max-desk:gap-3"
          >
            <.icon_button
              id={@id <> "-prev"}
              icon="hero-chevron-left-mini"
              label="Previous"
              size="sm"
              disabled={@gallery_index <= 0}
            />
            <span id={@id <> "-place"} class="text-meta text-graphite tabular-nums">
              {if @gallery_count > 1, do: "#{@gallery_index + 1} / #{@gallery_count}"}
            </span>
            <.icon_button
              id={@id <> "-next"}
              icon="hero-chevron-right-mini"
              label="Next"
              size="sm"
              disabled={@gallery_index >= @gallery_count - 1}
            />
          </div>
          <.icon_button
            id={@id <> "-close"}
            icon="hero-x-mark"
            label="Close image"
            tone={:quiet}
            phx-click={close_sheet(@id)}
          />
        </div>
        <div
          id={@id <> "-pan"}
          phx-hook=".ImageZoom"
          data-gallery
          data-image={@url}
          data-image-name={@image.name}
          data-linked={@linked}
          data-width={@image.width}
          data-height={@image.height}
          class="relative mx-auto min-h-0 max-w-full touch-manipulation overflow-auto overscroll-contain"
        >
          <img
            id={@id <> "-full"}
            phx-mounted={JS.ignore_attributes(["src", "data-lost"])}
            phx-hook={@linked && "OnticWeb.LinkedPlace.LinkedSmall"}
            data-src={@linked && @url}
            style={@linked && LinkedPlace.size(@image.width, @image.height)}
            alt={@label}
            draggable="false"
            class="peer o-viewer-image block h-auto max-w-full cursor-zoom-in data-lost:invisible"
          />
          <p
            :if={@linked}
            role="status"
            class="absolute inset-0 hidden place-content-center rounded-lg border border-line bg-well p-3 text-center text-body-sm text-pretty text-ink-2 peer-data-lost:grid"
          >
            {@linked} did not send this picture. It shows as soon as it comes.
          </p>
        </div>
        <script :type={Phoenix.LiveView.ColocatedHook} name=".ImageZoom">
          import {attachImageViewer} from "@/js/image_gallery.js"

          export default {
            mounted() { this.viewer = attachImageViewer(this.el) },
            updated() { this.viewer?.sync() },
            destroyed() { this.viewer?.destroy() }
          }
        </script>
      </.sheet>
    </div>
    """
  end

  # Any other file they sent reads as its name and downloads on a tap
  # (ontic.web.threads.req.file_attachments).
  defp image_thumbnail(assigns) do
    ~H"""
    <.button
      id={@id}
      href={Ontic.Attachments.href(@image)}
      download={@image.name}
      size="sm"
      data-file-attachment
      aria-label={"Download " <> @image.name}
      class="min-w-0 max-w-full"
    >
      <.icon name={file_icon(@image.mime)} class="size-4 shrink-0" />
      <span class="truncate">{@image.name}</span>
    </.button>
    """
  end

  defp image_button(assigns) do
    ~H"""
    <.button
      id={@id <> "-open"}
      type="button"
      class={[
        "relative max-w-full overflow-hidden p-0 px-0!",
        !@draft && "w-full"
      ]}
      aria-label={"Open #{@label}"}
      aria-haspopup="dialog"
      phx-click={open_image(@id, @url)}
      data-lightbox-open={@id}
      data-gallery-src={@url}
      data-gallery-name={@image.name}
      data-gallery-label={@label}
      data-gallery-linked={@linked}
      data-gallery-width={@image.width}
      data-gallery-height={@image.height}
      data-picture={!@draft && @url}
      data-image={@url}
      data-image-name={@image.name}
    >
      <img
        id={@linked && @id <> "-small"}
        src={@url <> "?thumb=1"}
        phx-hook={@linked && "OnticWeb.LinkedPlace.LinkedSmall"}
        phx-mounted={@linked && JS.ignore_attributes(["src", "data-lost"])}
        data-src={@linked && @url <> "?thumb=1"}
        style={@linked && "aspect-ratio: #{@width / @height}"}
        loading="lazy"
        alt={@label}
        width={@width}
        height={@height}
        class={
          if @draft,
            do: "size-12 rounded-md object-cover",
            else: "peer h-auto w-full rounded-md object-contain data-lost:invisible"
        }
      />
      <span
        :if={@linked}
        class="absolute inset-0 hidden place-items-center bg-well peer-data-lost:grid"
      >
        <.icon name="hero-photo" class="size-6 text-icon" />
      </span>
    </.button>
    """
  end

  defp open_image(id, url),
    do: JS.set_attribute({"src", url}, to: "#" <> id <> "-full") |> open_sheet(id)

  @doc """
  The files a `thread.show_file` call showed (ontic.web.threads.req.shown_files),
  in the thread and in the session reader: its caption, then one block per
  file, read where it lies as the block is drawn, and a quiet line for
  each file it could not show.
  """
  attr :entry, :map, required: true, doc: "a `:files` entry of `OnticWeb.ThreadLive.Entries`"
  attr :panel, :boolean, default: false, doc: "each file opens in the workbench beside the thread"

  def shown_files(assigns) do
    blocks =
      case assigns.entry do
        %{file_blocks: blocks} -> blocks
        entry -> hd(prepare_files([entry])).file_blocks
      end

    assigns = assign(assigns, :blocks, blocks)

    ~H"""
    <div id={@entry.id} class="md-prose text-body text-ink">
      <p :if={@entry[:caption]}>{@entry.caption}</p>
      <.file_block :for={block <- @blocks} block={block} panel={@panel} />
      <p :for={line <- @entry.missed} class="text-meta text-graphite">Could not show {line}</p>
    </div>
    """
  end

  # A shown file's lines, as OnticWeb.Markdown draws a fence: past 30
  # lines it shows 20 and Show all.
  @fold_at 30
  @fold_to 20

  @doc false
  def prepare_files(entries) do
    excerpts =
      for %{files: files} <- entries,
          file <- files,
          uniq: true,
          do: {file.path, file.from, file.to}

    excerpts =
      Map.new(excerpts, fn {path, from, to} = key ->
        {key, Ontic.Tools.Thread.excerpt(path, from, to)}
      end)

    paths = for {{path, _, _}, {:ok, _excerpt}} <- excerpts, do: path
    writers = Ontic.Shared.writer_actors(paths)

    Enum.map(entries, fn entry ->
      blocks =
        Enum.with_index(entry.files, fn file, index ->
          excerpt = excerpts[{file.path, file.from, file.to}]
          shown_file(file, "#{entry.id}-#{index}", excerpt, writers[file.path])
        end)

      Map.put(entry, :file_blocks, blocks)
    end)
  end

  defp shown_file(file, id, excerpt, writer) do
    case excerpt do
      {:ok, %{lines: lines, from: from, to: to, total: total}} ->
        Map.merge(file_lines(lines), %{
          id: id,
          name: file.name,
          from: from,
          range: range_words(from, to, total),
          lang: Ontic.Tools.Thread.language(file.path),
          writer: writer
        })

      {:error, why} ->
        %{id: id, name: file.name, error: why}
    end
  end

  @doc false
  def file_lines(lines) do
    n = length(lines)

    %{
      count: n,
      long?: n > @fold_at,
      lines:
        for {line, k} <- Enum.with_index(lines, 1) do
          %{
            text: if(line == "", do: "\n", else: line),
            indent: line_indent(line, 0),
            hidden?: n > @fold_at and k > @fold_to
          }
        end
    }
  end

  defp range_words(1, 1, 1), do: "1 line"
  defp range_words(1, total, total), do: "#{delimit(total)} lines"

  defp range_words(from, to, total),
    do: "lines #{delimit(from)}-#{delimit(to)} of #{delimit(total)}"

  # 2095 reads 2,095.
  defp delimit(n) when n >= 1000,
    do:
      "#{delimit(div(n, 1000))},#{n |> rem(1000) |> Integer.to_string() |> String.pad_leading(3, "0")}"

  defp delimit(n), do: Integer.to_string(n)

  # Leading spaces, a tab counting 2.
  defp line_indent(<<?\s, rest::binary>>, n), do: line_indent(rest, n + 1)
  defp line_indent(<<?\t, rest::binary>>, n), do: line_indent(rest, n + 2)
  defp line_indent(_line, n), do: n

  attr :block, :map, required: true
  attr :panel, :boolean, default: false

  # One shown file: the fence's bar with its path, range and language and
  # Copy, over its lines, each hanging inside its own indent.
  defp file_block(%{block: %{error: _why}} = assigns) do
    ~H"""
    <p id={@block.id} class="break-words text-meta text-graphite">
      Could not show {@block.name}: {@block.error}
    </p>
    """
  end

  defp file_block(assigns), do: file_figure(assigns)

  defp file_figure(assigns) do
    ~H"""
    <figure
      id={@block.id}
      class="md-code"
      data-file
      data-from={@block.from}
      data-long={@block.long?}
    >
      <div data-marker={@panel && @block.id} class="md-code-bar layer-sticky">
        <span class="min-w-0 break-words">
          <span data-path class="font-mono text-ink-2">{@block.name}</span>
          <span data-range>{" · " <> @block.range}</span>
          <span :if={@block.lang} data-lang>{" · " <> @block.lang}</span>
        </span>
        <.button :if={@block.long?} type="button" intent={:tertiary} size="xs" data-collapse-code>
          Collapse
        </.button>
        <.button
          type="button"
          intent={:tertiary}
          size="xs"
          data-copy-code
          aria-label={"Copy " <> @block.name}
        >
          <span data-copy-label>Copy</span>
        </.button>
        <OnticWeb.PartComponents.open_in_panel
          :if={@panel}
          key={@block.id}
          label={@block.name}
          size="xs"
        />
      </div>
      <p
        :if={@block.writer}
        data-shared-writer
        class="min-w-0 break-words px-3 text-meta text-graphite"
      >
        <%= case @block.writer do %>
          <% {:written, agent, at} -> %>
            <span phx-no-format>Written by <.who actor={writer_mark(agent)} class="max-w-full align-middle"><span class="min-w-0 break-words">{agent.name}</span></.who> {Stamp.at(at, DateTime.utc_now())}</span>
          <% :changed -> %>
            Changed since it was shared.
        <% end %>
      </p>
      <pre phx-no-format><code class={@block.lang && "language-" <> @block.lang}><span :for={line <- @block.lines} class={["l", line.hidden? && "md-x"]} style={"--i:#{line.indent}"}>{line.text}</span></code></pre>
      <button :if={@block.long?} type="button" class="md-code-more" data-show-all>
        Show all {@block.count} lines
      </button>
    </figure>
    """
  end

  @doc """
  What the workbench's list says of the files of one `:files` entry. A block read already goes
  along, and one of this machine is read again when it is opened (`panel_file/1`).
  """
  @spec file_briefs(map()) :: [map()]
  def file_briefs(entry) do
    for %{range: range} = block <- entry[:file_blocks] || [] do
      %{
        key: block.id,
        id: block.id,
        title: block.name,
        line: Enum.join([range | List.wrap(block.lang)], " · "),
        icon: "hero-document-text-mini",
        state: "File",
        asks?: false,
        at: entry[:at],
        part: :file,
        entry: entry,
        block: block
      }
    end
  end

  attr :block, :map, required: true

  @doc "A shown file in the workbench, whole."
  def panel_file(assigns) do
    assigns =
      update(assigns, :block, fn
        %{lines: lines} = block ->
          %{
            block
            | id: "wb-" <> block.id,
              long?: false,
              lines: Enum.map(lines, &%{&1 | hidden?: false})
          }

        block ->
          %{block | id: "wb-" <> block.id}
      end)

    ~H"<.file_block block={@block} />"
  end

  defp writer_mark(%{pick: :template}), do: %{kind: :worker_template}
  defp writer_mark(%{pick: pick}), do: pick
  defp writer_mark(agent), do: agent

  attr :id, :string, required: true
  attr :run, :string, default: nil

  defp reply_actions(assigns) do
    ~H"""
    <div
      :if={@run}
      class="o-copy-row ml-auto flex shrink-0 items-center gap-1 max-desk:gap-5 max-desk:pr-2"
    >
      <.icon_button
        id={@id <> "-copy"}
        icon="hero-document-duplicate-micro"
        label="Copy reply"
        size="xs"
        phx-hook=".CopyReply"
        data-run={@run}
      />
      <.icon_button
        id={@id <> "-more"}
        icon="hero-ellipsis-horizontal-micro"
        label="More actions"
        size="xs"
        expanded={false}
        aria-haspopup="menu"
        data-msg-more={@run}
      />
      <span
        data-copy-label
        aria-live="polite"
        class="absolute right-0 top-full rounded-md bg-raised px-2 text-caption font-semibold text-graphite empty:hidden"
      >
      </span>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyReply">
      export default {
        mounted() {
          this.copy = async () => {
            const label = this.el.parentElement.querySelector("[data-copy-label]")
            const text = this.pushEvent("copy_reply", {id: this.el.dataset.run}).then(reply => {
              if (typeof reply.text === "string") return reply.text
              throw new Error()
            })
            try {
              // Start the write within the click, before the server sends the reply.
              if (window.ClipboardItem && navigator.clipboard?.write) {
                const blob = text.then(value => new Blob([value], {type: "text/plain"}))
                await navigator.clipboard.write([new ClipboardItem({"text/plain": blob})])
              } else {
                await navigator.clipboard.writeText(await text)
              }
              label.textContent = "Copied"
            } catch {
              label.textContent = "Try copying again"
            }
            clearTimeout(this.resetLabel)
            this.resetLabel = setTimeout(() => { label.textContent = "" }, 1400)
          }
          this.el.addEventListener("click", this.copy)
        },
        destroyed() {
          this.el.removeEventListener("click", this.copy)
          clearTimeout(this.resetLabel)
        },
      }
    </script>
    """
  end

  attr :id, :string, default: nil
  attr :thread, :map, default: nil
  attr :at, :any, default: nil

  attr :answer, :map,
    default: nil,
    doc: "what answered the turn (`Entries.answered/4`), nil for what runs now"

  attr :reply, :string, default: nil
  attr :run, :string, default: nil

  # The agent's head line, on the thread's one text edge: its
  # name and time, gap-head-after above the first line. A mark that is a harness's is the one
  # that answered this turn, and its model follows the time when the thread runs on another
  # one now (ontic.web.threads.req.turn_provenance). From the hang
  # breakpoint the 24 px mark hangs in the margin, 12 px left of the text;
  # narrower, where the lane leaves no room for it, and on the phone, a
  # 20 px mark sits in the line. Its time names the day unless that
  # is today: a search or a link lands far below the day's own line.
  @doc false
  def agent_head(assigns) do
    %{thread: thread, answer: answer} = assigns

    assigns =
      assign(assigns,
        harness: head_harness(thread, answer),
        name: answer[:name] || (thread && thread.name)
      )

    ~H"""
    <div
      id={@id}
      class="relative mb-(--o-gap-head-after) flex min-w-0 max-w-(--o-measure) items-center gap-2 text-prose"
    >
      <span class="absolute top-1/2 right-full mr-3 hidden -translate-y-1/2 hang:block">
        <.agent_mark :if={@thread} mark={@thread.mark} size={24} harness={@harness} />
      </span>
      <%!-- No taller than the name, so nothing moves as a panel beside the thread takes the lane. --%>
      <span class="h-5 shrink-0 leading-none hang:hidden">
        <.agent_mark :if={@thread} mark={@thread.mark} size={20} harness={@harness} />
      </span>
      <b class="min-w-0 truncate text-body-sm font-semibold">{@name}</b>
      <time :if={@at} class="shrink-0 text-caption text-graphite tabular-nums">
        {Stamp.stamp(@at)}
      </time>
      <%!-- Empty until the thread runs on another model. "turn-models" writes here too. --%>
      <span
        data-slot="model"
        class="-ml-1 min-w-0 truncate text-caption text-graphite empty:hidden"
        phx-no-format
      >{@answer[:note] && "· #{@answer.note}"}</span>
      <.reply_actions :if={@run} id={@reply} run={@run} />
    </div>
    """
  end

  @doc """
  An agent message's text as rendered markdown (\`OnticWeb.Markdown\`), with
  every [[f-...]] marker outside code drawn as a citation chip: dashed for
  an unreviewed fact, solid for a confirmed one, linking to the fact's
  panel. No marker's raw text shows. \`open\` marks a message still
  streaming, which renders with its open syntax closed. \`streaming\` marks a
  message whose text reached this page live: its new blocks fade in
  (ontic.web.threads.req.paced_page), and a fence's Show all or a fold they
  opened stays open through each release. \`evidence\` :fold folds a
  trailing Evidence section in place; :row leaves it out, for the turn's
  evidence row to show. `parts` are the message's parts already rendered
  (`reply_parts/3`), so a message drawn again for its chips is not parsed
  again.
  """
  attr :text, :string, required: true
  attr :parts, :list, default: nil
  attr :facts, :map, default: %{}
  attr :tickets, :map, default: %{}

  attr :links, :map,
    default: nil,
    doc: "`OnticWeb.Entities.links/0`: turns on links to projects, agents, threads and sessions"

  attr :id, :string, required: true
  attr :open, :boolean, default: false
  attr :streaming, :boolean, default: false
  attr :evidence, :atom, default: :fold, values: [:fold, :row]
  attr :ref_sheet, :string, default: nil

  def message_text(assigns) do
    parts =
      assigns.parts ||
        parts(
          assigns.text,
          assigns.id,
          assigns.open,
          assigns.evidence,
          assigns.ref_sheet,
          assigns.links,
          assigns.facts
        )

    assigns = assign(assigns, :parts, parts)

    ~H"""
    <div
      id={@id <> "-text"}
      class="md-prose text-body text-ink"
      data-streaming={@streaming}
      phx-hook={@streaming && "#{inspect(__MODULE__)}.KeepOpen"}
      phx-no-format
    ><.prose_parts id={@id} parts={@parts} facts={@facts} tickets={@tickets} links={@links} /></div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".KeepOpen">
      // A message patched on each release keeps what the owner opened in it: a
      // fence's Show all and an opened fold, matched by their place, since a
      // release only adds blocks after them.
      export default {
        beforeUpdate() {
          this.kept = {
            all: [...this.el.querySelectorAll(".md-code")].map(c => c.hasAttribute("data-all")),
            open: [...this.el.querySelectorAll("details")].map(d => d.open),
          }
        },
        updated() {
          if (!this.kept) return
          this.el.querySelectorAll(".md-code").forEach((c, i) => { if (this.kept.all[i]) c.setAttribute("data-all", "") })
          this.el.querySelectorAll("details").forEach((d, i) => { if (this.kept.open[i]) d.open = true })
        },
      }
    </script>
    """
  end

  @doc """
  A finished thread message's parts as `message_text/1` draws them in the
  thread, its Evidence left for the turn's row: what a page keeps for a
  message it may draw again.
  """
  @spec reply_parts(String.t(), String.t(), String.t() | nil, Entities.links() | nil) ::
          [Markdown.part()]
  def reply_parts(text, id, ref_sheet, links \\ nil),
    do: parts(text, id, false, :row, ref_sheet, links)

  defp parts(text, id, open?, evidence, ref_sheet, links, facts \\ %{}) do
    text = if evidence == :row, do: elem(Markdown.evidence(text), 0), else: text

    Markdown.parts(
      text,
      [open: open?, id: id, evidence: evidence == :fold, ref_sheet: ref_sheet] ++
        entities(links) ++ tickets(facts)
    )
  end

  @doc "The `OnticWeb.Markdown` option for the tickets that a linked machine sent among `facts`."
  @spec tickets(map()) :: keyword()
  def tickets(facts) do
    prefixes =
      for {{:ticket, key}, %{}} <- facts,
          uniq: true,
          do: key |> Markdown.ticket_id() |> String.split("-") |> hd()

    if prefixes == [], do: [], else: [tickets: prefixes]
  end

  @doc "The `OnticWeb.Markdown` option that turns on a page's links, none without them."
  @spec entities(Entities.links() | nil) :: keyword()
  def entities(nil), do: []
  def entities(%{vocab: vocab}), do: [entities: vocab]

  # The outer stream row is inserted on each release. A component keeps the
  # keyed block diffs between inserts, so only the changed tail goes on the wire.
  @impl Phoenix.LiveComponent
  def update(%{message: %{drawn: drawn}}, %{assigns: %{drawn: newer}} = socket)
      when drawn < newer,
      do: {:ok, socket}

  # The rest is as its row drew it (`OnticWeb.LiveReply`).
  def update(%{piece: message, links: links}, socket) do
    socket.assigns
    |> Map.take([:id, :facts, :tickets, :thread, :ref_sheet])
    |> Map.merge(%{message: message, links: links})
    |> update(socket)
  end

  def update(%{message: message} = assigns, socket) do
    open? = !message.done
    source = {message.text, open?}

    socket =
      if socket.assigns[:source] == source or (socket.assigns[:finished?] == true and !open?) do
        socket
      else
        {blocks, cache} =
          Markdown.reply_blocks(
            message.text,
            message.id,
            open?,
            socket.assigns[:cache],
            [ref_sheet: assigns.ref_sheet] ++
              entities(assigns[:links]) ++ tickets(assigns[:facts] || %{})
          )

        assign(socket,
          blocks: blocks,
          source: if(open?, do: source),
          cache: if(open?, do: cache),
          finished?: !open?
        )
      end

    shown =
      assigns
      |> Map.take([:id, :facts, :tickets, :thread, :ref_sheet])
      |> Map.merge(Map.take(message, [:at, :head?, :streaming, :drawn]))
      |> Map.put(:links, found(assigns[:links]))
      |> Map.put(:reply_run, message[:reply_run])
      |> Map.put(:answer, message[:answer])

    {:ok, assign(socket, shown)}
  end

  # A key the page looked up and found nothing for draws as before, so it
  # never redraws a streaming reply's settled blocks.
  defp found(nil), do: nil
  defp found(links), do: %{links | known: Map.reject(links.known, &is_nil(elem(&1, 1)))}

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <article id={@id} data-entry="agent" data-head={@head?} phx-hook=".ReplyRefs" class="min-w-0">
      <.agent_head
        :if={@head? || @reply_run}
        id={@id <> "-head"}
        thread={@thread}
        at={@at}
        answer={@answer}
        reply={@id}
        run={@reply_run}
      />
      <div id={@id <> "-text"} class="md-prose text-body text-ink" data-streaming={@streaming}>
        <div
          :for={{id, parts} <- @blocks}
          :key={id}
          id={id}
          class="contents reply-block"
          phx-no-format
        ><.prose_parts id={id} parts={parts} facts={@facts} tickets={@tickets} links={@links} /></div>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ReplyRefs">
        export default {
          mounted() { this.labelPaths() },
          updated() { this.labelPaths() },
          labelPaths() {
            const refs = this.el.querySelectorAll("[data-ref-file]")
            const paths = new Map()
            for (const ref of refs) {
              const {refFile, proseRef} = ref.dataset
              if (!paths.has(refFile)) paths.set(refFile, new Set())
              paths.get(refFile).add(proseRef.replace(/:\d+(?:-\d+)?$/, ""))
            }
            for (const ref of refs) {
              const {refFile, refShort, refParent} = ref.dataset
              const label = paths.get(refFile).size > 1 ? refParent : refShort
              if (ref.textContent !== label) ref.textContent = label
            }
          },
        }
      </script>
    </article>
    """
  end

  @doc false
  def reference_sheet(assigns) do
    ~H"""
    <div id="thread-reference-host" phx-hook=".ReferenceSheet" class="relative h-0">
      <.sheet id="thread-reference" align={:start} follow role="dialog" aria-label="Reference">
        <div id="thread-reference-content" phx-update="ignore" class="grid gap-3">
          <p class="text-caption font-semibold text-graphite" data-ref-label>Reference</p>
          <code class="font-mono text-body-sm text-ink wrap-anywhere" data-ref-value></code>
          <div class="flex flex-wrap justify-end gap-1.5">
            <.button
              intent={:tertiary}
              size="sm"
              type="button"
              data-ref-open
              hidden
            >
              <.icon name="hero-arrow-top-right-on-square-micro" class="size-3.5" />
              <span>Open in editor</span>
            </.button>
            <.button intent={:tertiary} size="sm" type="button" data-copy="">
              <.icon name="hero-document-duplicate-micro" class="size-3.5" />
              <span data-copy-label>Copy</span>
            </.button>
          </div>
        </div>
      </.sheet>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".ReferenceSheet">
      export default {
        mounted() {
          this.currentPath = null
          this.openBtn = this.el.querySelector("[data-ref-open]")
          this.onOpenEditor = () => {
            if (!this.currentPath) return
            this.pushEvent("open_in_editor", {path: this.currentPath})
          }
          this.openBtn?.addEventListener("click", this.onOpenEditor)
          this.open = event => {
            const ref = event.target.closest("button[data-prose-ref]")
            const sheet = this.el.querySelector("#thread-reference")
            if (!ref || ref.getAttribute("aria-controls") !== sheet.id) return

            // The shared overlay handles positioning, Escape, and focus return.
            const anchor = "#" + CSS.escape(ref.id)
            const value = ref.dataset.proseRef
            const isPath = "refPath" in ref.dataset
            const label = isPath ? "Full path" : "Full ID"
            this.el.querySelector("[data-ref-label]").textContent = label
            this.el.querySelector("[data-ref-value]").textContent = value
            this.el.querySelector("[data-copy]").dataset.copy = value
            if (this.openBtn) {
              const openable = isPath && typeof value === "string" && value.startsWith("/")
              this.currentPath = openable ? value : null
              this.openBtn.hidden = !openable
            }
            this.js().setAttribute(sheet, "data-trigger", anchor)
            this.js().setAttribute(sheet, "data-anchor", anchor)
            this.js().setAttribute(sheet, "aria-label", label)
            this.js().setAttribute(sheet, "data-state", "open")
          }
          document.addEventListener("click", this.open)
        },
        destroyed() {
          document.removeEventListener("click", this.open)
          this.openBtn?.removeEventListener("click", this.onOpenEditor)
        },
      }
    </script>
    """
  end

  # One component per part with nothing between them, so no whitespace
  # lands between a chip and the punctuation after it. The session reader's
  # turns carry one map, so it passes a ticket in `facts` under
  # {:ticket, id}.
  attr :id, :string, required: true
  attr :parts, :list, required: true
  attr :facts, :map, default: %{}
  attr :tickets, :map, default: %{}
  attr :links, :map, default: nil

  defp prose_parts(assigns) do
    ~H"""
    <.prose_part
      :for={part <- @parts}
      part={part}
      id={@id}
      facts={@facts}
      tickets={@tickets}
      links={@links}
    />
    """
  end

  defp prose_part(%{part: {:html, html}} = assigns) do
    assigns = assign(assigns, :html, html)
    ~H"{raw(@html)}"
  end

  defp prose_part(%{part: {:ref, ref, i}} = assigns) do
    assigns = assign(assigns, ref: ref, i: i, fact: assigns.facts[ref])

    ~H"""
    <FactComponents.chip
      ref={@ref}
      id={"#{@id}-chip-#{@i}"}
      fact={@fact && @fact.fact}
      href={@fact && @fact.href}
      patch={@fact && @fact[:patch] == true}
      label={prose_label(@fact)}
      now={replacement_value(@fact)}
    />
    """
  end

  defp prose_part(%{part: {:ticket_ref, ref, form, i}} = assigns) do
    assigns =
      assign(assigns,
        ref: Markdown.ticket_id(ref),
        form: form,
        i: i,
        ticket: assigns.tickets[ref] || assigns.facts[{:ticket, ref}]
      )

    ~H"""
    <.ticket_ref id={"#{@id}-ticket-#{@i}"} ref={@ref} form={@form} ticket={@ticket} />
    """
  end

  defp prose_part(%{part: {:entity, kind, key, label, i}} = assigns) do
    path = Markdown.page_path(kind, key)

    case entity_words(Entities.lookup(assigns.links, kind, key), key, label, path) do
      nil ->
        ~H""

      {:text, words} ->
        assigns = assign(assigns, :words, words)
        ~H"{@words}"

      {:aside, words, note} ->
        assigns = assign(assigns, words: words, aside: Markdown.aside(note))
        ~H"{@words}{raw(@aside)}"

      {entity, words} ->
        assigns = assign(assigns, i: i, entity: entity, words: words)

        ~H"""
        <.entity_ref id={"#{@id}-entity-#{@i}"} entity={@entity} label={@words} />
        """
    end
  end

  # Each clause renders with no whitespace around it, so the punctuation
  # after an id stays against it.
  defp prose_part(%{part: {:uuid_ref, id, html, i}} = assigns) do
    case Entities.lookup(assigns.links, :uuid, id) do
      :hidden ->
        ~H""

      :unknown ->
        assigns = assign(assigns, :html, html)
        ~H"{raw(@html)}"

      entity ->
        assigns = assign(assigns, i: i, entity: entity)

        ~H"""
        <.entity_ref id={"#{@id}-uuid-#{@i}"} entity={@entity} label={@entity.name} />
        """
    end
  end

  defp prose_part(%{part: {:pull_ref, key, form, label, i}} = assigns) do
    case Entities.lookup(assigns.links, :pull, key) do
      %{} = pull ->
        assigns = assign(assigns, i: i, pull: pull, form: form, label: label)

        ~H"""
        <.pull_ref id={"#{@id}-pull-#{@i}"} pull={@pull} form={@form} label={@label} />
        """

      _hidden_or_unknown ->
        assigns = assign(assigns, :html, Markdown.pull_html(key, form, label))
        ~H"{raw(@html)}"
    end
  end

  defp prose_part(%{part: {:card_ref, ref, form, i}} = assigns) do
    case Entities.lookup(assigns.links, :card, ref) do
      %{} = card ->
        assigns = assign(assigns, i: i, card: card, form: form, ref: ref)

        ~H"""
        <.card_ref id={"#{@id}-card-#{@i}"} card={@card} form={@form} ref={@ref} />
        """

      _hidden_or_unknown ->
        assigns = assign(assigns, :ref, ref)
        ~H"{@ref}"
    end
  end

  # A commit that this machine has opens on GitHub (ontic.web.threads.req.commit_links).
  defp prose_part(%{part: {:commit_ref, key, form, html, _i}} = assigns) do
    commit =
      with commit when not is_map(commit) <- Entities.lookup(assigns.links, :commit, key), do: nil

    assigns = assign(assigns, :html, Markdown.commit_html(key, form, html, commit))
    ~H"{raw(@html)}"
  end

  # A build that this machine has read about opens the update page at it
  # (ontic.web.threads.req.build_links).
  defp prose_part(%{part: {:build_ref, version, label, html, i}} = assigns) do
    case Entities.lookup(assigns.links, :build, version) do
      %{} = build ->
        assigns = assign(assigns, i: i, build: build, label: label)

        ~H"""
        <.entity_ref id={"#{@id}-build-#{@i}"} entity={@build} label={@label} />
        """

      _unknown ->
        assigns = assign(assigns, :html, html)
        ~H"{raw(@html)}"
    end
  end

  # What Ontic knows of an issue, a message or an error elsewhere
  # (ontic.web.threads.req.outside_links).
  defp prose_part(%{part: {:outside_ref, key, form, label, html, i}} = assigns) do
    case Entities.lookup(assigns.links, :outside, key) do
      %{} = thing ->
        assigns = assign(assigns, i: i, thing: thing, form: form, label: label)

        ~H"""
        <.outside_ref id={"#{@id}-outside-#{@i}"} thing={@thing} form={@form} label={@label} />
        """

      _hidden_or_unknown ->
        assigns = assign(assigns, :html, html)
        ~H"{raw(@html)}"
    end
  end

  # Names before ids: a project or agent written as its bare slug or path reads as its name.
  # Words the agent chose for a link read as written. A link that leads nowhere says so, and so
  # does one to the thread that the page shows.
  defp entity_words(:hidden, _key, _label, _path), do: nil

  defp entity_words(:unknown, key, label, path) when label in [key, path],
    do: {:text, label}

  defp entity_words(nowhere, _key, label, path) when nowhere in [:unknown, :away] do
    words = if label == path, do: PageLinks.words(path), else: label
    {:aside, words, Markdown.nowhere()}
  end

  defp entity_words(entity, key, label, path) do
    bare? = label in [key, path]

    cond do
      PageLinks.at?(entity.href) and bare? -> {:text, "this thread"}
      PageLinks.at?(entity.href) -> {:aside, label, "this thread"}
      not bare? -> {entity, label}
      entity.kind == :page -> {entity, PageLinks.words(entity.href)}
      true -> {entity, entity.name}
    end
  end

  @doc """
  A project, agent, thread or session named in prose
  (ontic.web.threads.req.entity_links). A project reads as the words the
  agent wrote after its glyph, an agent after its mark, and as its name
  when the agent wrote only its slug, both in semibold
  ink over a hairline that turns ink on hover or focus, with no fill. A
  thread or session reads as a chip: its agent's mark with its presence
  ring, its title, a text lamp while it waits on the owner or is stuck, and
  for a session that ended, when. Each opens its page in Ontic through
  `<.link navigate>`, never a new tab. On the phone it takes taps in its own line, and in 44 px
  when it stands alone in its paragraph, list item or cell. Another page of Ontic is a plain link, and a file opens in a new
  tab.
  """
  attr :id, :string, required: true
  attr :entity, :map, required: true, doc: "what `OnticWeb.Entities` knows"
  attr :label, :string, required: true

  def entity_ref(%{entity: %{kind: :page, href: href}} = assigns) do
    if href =~ "/files/a/",
      do: ~H|<a href={@entity.href} target="_blank" id={@id} data-entity="page">{@label}</a>|,
      else: ~H|<.link navigate={@entity.href} id={@id} data-entity="page">{@label}</.link>|
  end

  def entity_ref(%{entity: %{kind: kind}} = assigns) when kind in [:project, :agent] do
    ~H"""
    <.link
      navigate={@entity.href}
      id={@id}
      class="md-entity"
      data-entity={@entity.kind}
      data-entity-name={@entity.name}
      phx-no-format
    ><%= if @entity.kind == :project do %><Glyphs.kind_glyph kind={:project} class="size-3" /><% else %><.agent_mark mark={@entity.mark} size={14} /><% end %><span>{@label}</span></.link>
    """
  end

  def entity_ref(assigns) do
    assigns =
      assign(assigns,
        lamp: entity_lamp(assigns.entity[:presence]),
        ended_at: assigns.entity[:ended_at]
      )

    ~H"""
    <.link
      navigate={@entity.href}
      id={@id}
      class="o-chip relative text-ink"
      data-entity={@entity.kind}
      data-entity-name={@entity.name}
      data-entity-id={@entity.id}
      phx-no-format
    ><.agent_mark mark={@entity.mark} size={14} presence={@entity[:presence]} harness={@entity[:harness]} /><span class="md-entity-title">{@entity.name}</span><ShellComponents.lamp :if={@lamp} kind={elem(@lamp, 0)} variant={:text} class="md-entity-meta">{elem(@lamp, 1)}</ShellComponents.lamp><span :if={@ended_at} class="md-entity-meta text-graphite">ended {Stamp.at(@ended_at)}</span></.link>
    """
  end

  @doc """
  A pull request named in prose (ontic.web.threads.req.pull_links): the words the agent wrote for
  it, or its title where they wrote its number or address alone, then its number and its state in
  gray (`OnticWeb.PullLinks.says/2`). It opens on the PRs page. A number that the reply linked
  before (`form` :again) reads as it was written.
  """
  attr :id, :string, required: true
  attr :pull, :map, required: true, doc: "what `OnticWeb.PullLinks.find/2` knows"
  attr :form, :atom, required: true
  attr :label, :string, required: true

  def pull_ref(assigns) do
    %{pull: pull, form: form, label: label} = assigns
    words = if form in [:link, :again], do: label, else: pull.name
    says = if form != :again, do: PullLinks.says(pull, words)
    # One of a linked machine that no list here has opens on GitHub.
    away? = String.starts_with?(pull.href, "https://")

    to =
      if away?,
        do: %{href: pull.href, target: "_blank", rel: "noopener noreferrer"},
        else: %{navigate: pull.href}

    assigns = assign(assigns, words: words, says: says, to: to, away?: away?)

    ~H"""
    <.link
      {@to}
      id={@id}
      class="o-chip relative text-ink"
      data-entity="pull"
      data-entity-name={@pull.name}
      title={PullLinks.hover(@pull)}
      phx-no-format
    ><.icon name="hero-code-bracket-square-micro" class="size-3.5 text-graphite" /><span class="md-entity-title">{@words}</span><span :if={@says} class="md-entity-meta ml-(--o-sp-0_5)! whitespace-normal! text-graphite"> {@says}</span><span :if={@away?} class="hero-arrow-top-right-on-square-micro md-url-icon" aria-hidden="true"></span></.link>
    """
  end

  @doc """
  A Jira issue, a Slack message or a Sentry error named in prose
  (ontic.web.threads.req.outside_links): the words the agent wrote for it, or its name where they
  wrote its address alone, then in gray what Ontic knows more (`OnticWeb.OutsideLinks.says/2`).
  It opens where it is. An issue of which Ontic knows only the place is a plain link, and so is an
  id that the reply named before (`form` :again).
  """
  attr :id, :string, required: true
  attr :thing, :map, required: true, doc: "what `OnticWeb.OutsideLinks.find/1` knows"
  attr :form, :atom, required: true
  attr :label, :string, required: true

  def outside_ref(assigns) do
    %{thing: thing, form: form, label: label} = assigns
    words = if form == :address, do: thing.name, else: label
    plain? = form == :again or OutsideLinks.plain?(thing)
    says = if not plain?, do: OutsideLinks.says(thing, words)
    assigns = assign(assigns, words: words, says: says, plain?: plain?)

    ~H"""
    <a
      href={@thing.href}
      target="_blank"
      rel="noopener noreferrer"
      id={@id}
      class={if !@plain?, do: "o-chip relative text-ink"}
      data-entity="outside"
      data-entity-name={@thing.name}
      title={OutsideLinks.hover(@thing)}
      phx-no-format
    ><.icon :if={!@plain?} name={outside_icon(@thing.service)} class="size-3.5 text-graphite" /><span class={if !@plain?, do: "md-entity-title"}>{@words}</span><span :if={@says} class="md-entity-meta ml-(--o-sp-0_5)! whitespace-normal! text-graphite"> {@says}</span><span class="hero-arrow-top-right-on-square-micro md-url-icon" aria-hidden="true"></span></a>
    """
  end

  defp outside_icon(:jira), do: "hero-bookmark-square-micro"
  defp outside_icon(:slack), do: "hero-chat-bubble-left-micro"
  defp outside_icon(:sentry), do: "hero-bug-ant-micro"

  @doc """
  A decision card named in prose (ontic.web.threads.req.card_links): its title, then its ref and
  their answer in gray (`OnticWeb.CardLinks.says/2`). It opens the card on Home. A ref that the
  reply named before (`form` :again) reads as it was written.
  """
  attr :id, :string, required: true
  attr :card, :map, required: true, doc: "what `OnticWeb.CardLinks.find/1` knows"
  attr :form, :atom, required: true
  attr :ref, :string, required: true

  def card_ref(assigns) do
    %{card: card, form: form, ref: ref} = assigns
    again? = form == :again

    assigns =
      assign(assigns,
        words: if(again?, do: ref, else: card.name),
        says: if(!again?, do: CardLinks.says(card, ref))
      )

    ~H"""
    <.link
      navigate={@card.href}
      id={@id}
      class="o-chip relative text-ink"
      data-entity="card"
      data-entity-name={@card.name}
      title={@card.title}
      phx-no-format
    ><.icon name="hero-check-circle-micro" class="size-3.5 text-graphite" /><span class="md-entity-title">{@words}</span><span :if={@says} class="md-entity-meta ml-(--o-sp-0_5)! whitespace-normal! text-graphite"> {@says}</span></.link>
    """
  end

  defp entity_lamp(:waiting), do: {"turn", Presence.word(:waiting)}
  defp entity_lamp(:stuck), do: {"stuck", Presence.word(:stuck)}
  defp entity_lamp(_presence), do: nil

  @doc """
  A ticket id in prose (ontic.web.threads.req.ticket_chips). A ticket the
  page knows reads as a chip: the ticket glyph and the id as written, in
  the line's own height. On the phone it takes taps in its own line, and in
  44 px when it stands alone in its paragraph, list item or cell. With an `href`
  (the session reader, the Tickets page) it links to the ticket's page;
  without one it opens the thread's ticket drawer. An id no board holds
  reads as it was written, text or code. A linked ticket keeps its label
  or falls back to the sanitized anchor when the board is hidden or missing.
  """
  attr :id, :string, required: true
  attr :ref, :string, required: true
  attr :form, :any, default: false, doc: "Inline code flag or sanitized Markdown link"
  attr :ticket, :map, default: nil, doc: "%{board: slug, title: title} with an optional href"

  def ticket_ref(%{ticket: nil, form: {:link, _, anchor}} = assigns) do
    assigns = assign(assigns, :anchor, anchor)
    ~H"{raw(@anchor)}"
  end

  def ticket_ref(%{ticket: nil, form: true} = assigns) do
    ~H"<code>{@ref}</code>"
  end

  def ticket_ref(%{ticket: nil} = assigns) do
    ~H"{@ref}"
  end

  def ticket_ref(assigns) do
    {label, title} =
      case assigns.form do
        {:link, id, _} when id == assigns.ref -> {nil, assigns.ticket.title}
        {:link, label, _} -> {label, assigns.ref}
        _ -> {nil, nil}
      end

    ticket_chip(assign(assigns, label: label, title: title))
  end

  defp ticket_chip(%{ticket: %{href: href}} = assigns) when is_binary(href) do
    ~H"""
    <.link
      navigate={@ticket.href}
      id={@id}
      class="o-chip relative text-ink"
      data-ticket={@ref}
      aria-label={"#{@label || @ticket.title}, #{@ref}"}
      title={@title}
      phx-no-format
    ><Glyphs.kind_glyph kind={:ticket} class="size-3" /><span class={@label && "wrap-anywhere"}>{@label || @ref}</span></.link>
    """
  end

  defp ticket_chip(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      class="o-chip relative cursor-pointer text-ink"
      data-ticket={@ref}
      aria-haspopup="dialog"
      aria-controls="ticket-drawer"
      aria-label={"#{@label || @ticket.title}, #{@ref}"}
      title={@title}
      phx-click="open_ticket"
      phx-value-board={@ticket.board}
      phx-value-id={@ref}
      phx-no-format
    ><Glyphs.kind_glyph kind={:ticket} class="size-3" /><span class={@label && "wrap-anywhere"}>{@label || @ref}</span></button>
    """
  end

  @doc """
  The work row while a turn runs (ontic.web.threads.req.one_line_tool_rows):
  one line after the open message with a breathing dot, the running
  call's words, Writing, the last step or Thinking, and the turn's clock.
  The step count opens the running turn's Evidence drawer. While waiting
  on the owner it shows a turn lamp and a muted clock. It never changes height
  and gives way to the turn's evidence row when the turn ends.
  While the socket is down past the reconnect grace (the offline variant)
  the page cannot see the turn, so the row steps aside and the reconnect
  banner speaks for it.
  """
  attr :live, :map, required: true
  attr :progress, :map, default: nil
  attr :evidence, :string, default: nil

  attr :reopen, :any,
    default: nil,
    doc: "what opens the drawer, while `evidence` closes the open one"

  attr :expanded, :boolean, default: false
  attr :waiting, :boolean, required: true
  attr :since, :any, default: nil

  def work_row(assigns) do
    last = assigns.progress && assigns.progress.last
    assigns = assign(assigns, :last, if(assigns.live.text == "Thinking", do: last))

    ~H"""
    <div
      id="work-row"
      class="o-row flex min-w-0 items-center gap-2 text-body-sm text-graphite offline:hidden"
    >
      <span
        :if={!@waiting}
        class="o-row-glyph grid size-4 shrink-0 place-items-center"
        aria-hidden="true"
      >
        <span class="o-live-dot size-2 rounded-round bg-live shadow-glow-live"></span>
      </span>
      <span
        id="work-row-text"
        class={["min-w-0", !@waiting && "truncate"]}
        aria-live="polite"
      >
        <%= if @waiting do %>
          <ShellComponents.lamp
            kind="turn"
            variant={:text}
            size="body"
            class="pl-1 hang:pl-0 hang:[&>i]:absolute hang:[&>i]:left-3"
          >
            {Presence.word(:waiting)}
          </ShellComponents.lamp>
        <% else %>
          <%= if @last do %>
            Last · {Activity.words(@last)}<span :if={@last.status not in [:completed, :denied]}> ({@last.status})</span>
          <% else %>
            {@live.text}<span
              :if={@live.call && @live.call[:target]}
              class="max-desk:hidden"
            > {target_words(@live.call)}</span>
          <% end %>
        <% end %>
      </span>
      <.link
        :if={@progress}
        id="work-evidence"
        patch={@evidence}
        aria-expanded={to_string(@expanded)}
        aria-controls={@expanded && "evidence-drawer"}
        data-reopen={@reopen}
        aria-label={"#{if @expanded, do: "Close", else: "Open"} Evidence, #{@progress.done} #{plural("step", @progress.done)} finished"}
        class="inline-flex shrink-0 items-center gap-1 rounded-md px-1.5 text-meta text-ink-2 tabular-nums hover:bg-hover max-desk:min-h-(--o-hit)"
      >
        <%= if @progress.done > 0 do %>
          {@progress.done} {plural("step", @progress.done)}
        <% else %>
          Work
        <% end %>
        <.icon name="hero-chevron-right-micro" class="size-4" />
      </.link>
      <span
        :if={@since}
        class={[
          "shrink-0 text-caption font-semibold",
          if(!@waiting, do: "text-live-ink", else: "text-ink-2")
        ]}
      >
        <.clock id="work-row-clock" since={@since} />
      </span>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Clock">
        import {setWords} from "@/js/set_words.js"
        const clocks = new Set()
        let timer

        function schedule() {
          if (timer || clocks.size === 0 || document.hidden) return
          timer = setTimeout(() => {
            timer = undefined
            try {
              redraw()
            } finally {
              schedule()
            }
          }, 1000 - Date.now() % 1000)
        }

        function redraw() {
          const now = Date.now()
          for (const clock of clocks) clock.tick(now)
        }

        function stop() {
          clearTimeout(timer)
          timer = undefined
        }

        function visibilityChanged() {
          if (document.hidden) {
            stop()
          } else {
            schedule()
            redraw()
          }
        }

        function targetsFor(binding) {
          const root = document.getElementById(binding.id)
          if (!root) return []
          if (!binding.selector) return [root]

          try {
            return root.querySelectorAll(binding.selector)
          } catch (error) {
            if (error.name !== "SyntaxError") throw error
            return []
          }
        }

        function workerDuration(minutes) {
          if (minutes < 60) return minutes + " min"
          const hours = Math.floor(minutes / 60)
          const remaining = minutes % 60
          if (hours < 10 && remaining) return hours + " h " + remaining + " min"
          if (minutes < 2880) return hours + " h"
          return Math.floor(minutes / 1440) + " days"
        }

        function countdown(remaining) {
          if (remaining <= 0) return "due now"
          const seconds = Math.ceil(remaining / 1000)
          if (seconds < 60) return "in " + seconds + "s"
          const minutes = Math.ceil(remaining / 60000)
          if (minutes < 60) return "in " + minutes + " min"
          const hours = Math.floor(minutes / 60)
          const rem = minutes % 60
          if (hours < 24 && rem) return "in " + hours + " h " + rem + " min"
          if (hours < 48) return "in " + hours + " h"
          return "in " + Math.floor(hours / 24) + " days"
        }

        function words(format, elapsed) {
          const minutes = Math.floor(elapsed / 60000)
          const age = minutes ? minutes + " min ago" : "just now"

          switch (format) {
            case "age": return age
            case "checked": return "Checked " + age
            case "checked_phone": return "Checked " + age + "."
            case "running": return "Running for " + workerDuration(minutes)
            case "waiting": return "Waiting on you for " + workerDuration(minutes)
            case "long": {
              const pad = n => String(n).padStart(2, "0")
              const seconds = pad(Math.floor(elapsed / 1000) % 60)
              const hours = Math.floor(minutes / 60)
              return hours ? hours + ":" + pad(minutes % 60) + ":" + seconds : minutes + ":" + seconds
            }
            default: {
              const seconds = Math.round(elapsed / 1000)
              if (seconds < 60) return seconds + "s"
              if (seconds < 600) return Math.floor(seconds / 60) + ":" + String(seconds % 60).padStart(2, "0")
              return Math.round(seconds / 60) + " min"
            }
          }
        }

        export default {
          mounted() {
            if (clocks.size === 0) document.addEventListener("visibilitychange", visibilityChanged)
            this.checks = {}
            const event = this.el.dataset.clockEvent
            if (event) {
              this.handleEvent(event, checks => {
                this.checks = checks
                this.tick(Date.now())
              })
            }
            clocks.add(this)
            schedule()
            this.updated()
          },
          updated() {
            this.targets = JSON.parse(this.el.dataset.clockTargets || "[]")
            this.tick(Date.now())
          },
          destroyed() {
            clocks.delete(this)
            if (clocks.size === 0) {
              stop()
              document.removeEventListener("visibilitychange", visibilityChanged)
            }
          },
          tick(now) {
            if (this.el.dataset.since) {
              setWords(this.el, words(this.el.dataset.format || "clock", Math.max(0, now - Date.parse(this.el.dataset.since))))
            }
            if (this.el.dataset.until) {
              setWords(this.el, countdown(Date.parse(this.el.dataset.until) - now))
            }
            for (const binding of this.targets) {
              const update = this.checks[binding.source]
              const since = Math.max(Date.parse(binding.since), Date.parse(update || binding.since))
              const text = words(binding.format, Math.max(0, now - since))

              for (const target of targetsFor(binding)) setWords(target, text)
            }
          },
        }
      </script>
    </div>
    """
  end

  @doc """
  The subagents running for the thread (ontic.web.threads.req.subagent_strip),
  one row each, under the work row while their turn runs and under the
  thread after it ends, until each finishes. It sits outside the entries,
  so a subagent's progress never redraws one. While the socket is down
  past the reconnect grace it steps aside, as the work row does.

  `href` turns a subagent's id into the link that opens its transcript
  (ontic.web.threads.req.subagent_transcript), and `selected` is the one
  open, which carries the current bar.
  """
  attr :subagents, :list, required: true
  attr :href, :any, default: nil
  attr :selected, :string, default: nil

  def subagent_strip(assigns) do
    ~H"""
    <div
      :if={@subagents != []}
      id="subagent-strip"
      role="status"
      aria-live="polite"
      class="grid min-w-0 offline:hidden"
    >
      <.subagent_row
        :for={item <- @subagents}
        item={item}
        href={@href && @href.(item.work_id)}
        selected={@selected == item.work_id}
      />
    </div>
    """
  end

  @doc """
  One running subagent: the breathing dot, its name, then on the desk its
  type and what it does now in words, then its tool count, its tokens on
  the desk and its clock. The phone keeps the name, tool count and clock.
  With `href` the row is a link that opens its transcript, with a chevron,
  and the open one carries the 2 px ink bar.
  """
  attr :item, :map, required: true
  attr :href, :string, default: nil
  attr :selected, :boolean, default: false

  def subagent_row(%{href: href} = assigns) when is_binary(href) do
    ~H"""
    <.link
      id={"subagent-" <> @item.work_id}
      data-subagent={@item.work_id}
      patch={@href}
      aria-current={@selected && "true"}
      class={[
        "o-row o-row-link flex min-w-0 items-center gap-2 rounded-md text-body-sm text-graphite transition-colors duration-(--o-dur-fast) hover:bg-hover hover:text-ink",
        current_bar(:row)
      ]}
    >
      <.subagent_row_parts item={@item} />
      <.icon name="hero-chevron-right-micro" class="size-3.5 shrink-0 text-icon" />
    </.link>
    """
  end

  def subagent_row(assigns) do
    ~H"""
    <div
      id={"subagent-" <> @item.work_id}
      data-subagent={@item.work_id}
      class="o-row flex min-w-0 items-center gap-2 text-body-sm text-graphite"
    >
      <.subagent_row_parts item={@item} />
    </div>
    """
  end

  attr :item, :map, required: true

  defp subagent_row_parts(assigns) do
    action = assigns.item.last_action && Activity.doing(assigns.item.last_action)

    assigns =
      assign(assigns,
        action: action,
        uses: assigns.item.tool_uses || 0,
        model: subagent_words(assigns.item)
      )

    ~H"""
    <span class="o-row-glyph grid size-4 shrink-0 place-items-center" aria-hidden="true">
      <span class="o-live-dot size-2 rounded-round bg-live shadow-glow-live"></span>
    </span>
    <span class="min-w-0 flex-1">
      <span class="block truncate">
        <span class="font-semibold text-ink">{@item.name || "Subagent"}</span><span
          :if={@item.agent_type}
          class="max-desk:hidden"
        > · {@item.agent_type}</span><span
          :if={@model}
          data-model
          class="max-desk:hidden"
        > · {@model}</span><span
          :if={@action}
          data-doing
          class="max-desk:hidden"
        > · {@action}</span>
      </span>
      <span
        :if={@action}
        data-doing-phone
        class="block truncate text-caption text-graphite desk:hidden"
      >
        {@action}
      </span>
    </span>
    <span class="ml-auto flex shrink-0 items-center gap-2 text-caption tabular-nums">
      <span :if={@uses > 0}>{@uses} {plural("tool", @uses)}</span>
      <span :if={(@item.tokens || 0) > 0} class="max-desk:hidden">
        {tokens(@item.tokens)} tokens
      </span>
      <.clock
        id={"subagent-" <> @item.work_id <> "-clock"}
        since={@item.started_at}
        class="font-semibold text-live-ink"
      />
    </span>
    """
  end

  attr :entry, :map, required: true
  attr :counts, :string, default: nil

  defp compact_words(assigns) do
    ~H"""
    <.icon name="hero-arrows-pointing-in-micro" class="size-3.5 shrink-0 text-icon" />
    <span class="min-w-0 truncate font-semibold text-ink-2">Context compacted</span>
    <%= if @counts do %>
      <span aria-hidden="true">·</span>
      <span data-tokens class="shrink-0 tabular-nums">{@counts}</span>
    <% end %>
    <%= if @entry[:at] do %>
      <span aria-hidden="true" class="max-desk:hidden">·</span>
      <span class="shrink-0 tabular-nums max-desk:hidden">{Stamp.stamp(@entry.at)}</span>
    <% end %>
    """
  end

  # "182k → 24k" when the context's size after is known, "182k" when only
  # before is, nothing when neither.
  defp compact_counts(%{pre_tokens: pre, post_tokens: post})
       when is_integer(pre) and is_integer(post),
       do: "#{tokens(pre)} → #{tokens(post)}"

  defp compact_counts(%{pre_tokens: pre}) when is_integer(pre), do: tokens(pre)
  defp compact_counts(_entry), do: nil

  defp compact_label(entry) do
    Enum.join(
      Enum.reject(
        [
          "Context compacted",
          is_integer(entry[:pre_tokens]) && "#{tokens(entry.pre_tokens)} tokens before",
          is_integer(entry[:post_tokens]) && "#{tokens(entry.post_tokens)} after",
          entry[:at] && Stamp.at(entry.at)
        ],
        &(&1 in [nil, false])
      ),
      ", "
    )
  end

  attr :drawer, :map,
    required: true,
    doc: "%{id, state, trigger, pre_tokens, post_tokens, at, summary}"

  attr :close, :string, required: true

  @doc """
  The summary Claude wrote when it compacted the context
  (ontic.web.threads.req.compact_divider), in a drawer from the right on
  the desk and a sheet on the phone: what caused it, then the summary as
  the thread's prose. It loads on open, from the harness's storage only.
  """
  def compact_drawer(assigns) do
    ~H"""
    <.sheet
      id="compact-drawer"
      close={JS.patch(@close)}
      desk={:drawer}
      detents={[:large]}
      key={@drawer.id}
      pad={false}
      role="dialog"
      aria-labelledby="compact-drawer-title"
    >
      <header class="flex shrink-0 items-start gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
        <span class="grid size-7 shrink-0 place-items-center rounded-md bg-well text-icon">
          <.icon name="hero-arrows-pointing-in-micro" class="size-4" />
        </span>
        <div class="grid min-w-0 flex-1 gap-0.5">
          <h2 id="compact-drawer-title" class="text-body leading-body-sm font-semibold text-ink">
            Context compacted
          </h2>
          <.compact_cause drawer={@drawer} />
        </div>
        <.icon_button
          patch={@close}
          id="compact-close"
          icon="hero-x-mark"
          label="Close"
          class="-mt-2 -mr-2"
        />
      </header>
      <div
        id="compact-drawer-body"
        data-state={@drawer.state}
        class="grid min-h-0 min-w-0 flex-1 content-start gap-3 overflow-y-auto overscroll-contain px-4 pt-3 pb-safe-sheet"
      >
        <%= case @drawer.state do %>
          <% :loading -> %>
            <p
              id="compact-loading"
              class="flex items-center gap-2 text-meta text-graphite"
              aria-busy="true"
            >
              <.spinner /> Loading the summary
            </p>
          <% :ok -> %>
            <div id="compact-summary" class="md-prose text-body text-ink">
              {raw(Markdown.to_html(@drawer.summary, from: PageLinks.from()))}
            </div>
          <% :error -> %>
            <p id="compact-error" class="text-meta text-graphite">{@drawer.error}</p>
          <% _gone -> %>
            <p id="compact-gone" class="text-meta text-graphite">
              The summary is no longer saved for this session.
            </p>
        <% end %>
      </div>
    </.sheet>
    """
  end

  attr :drawer, :map, required: true

  # What caused it, when, and the context's size before and after:
  # "[Claude] compacted on its own at 23:10 · 182k → 24k tokens". Only
  # Claude keeps a summary, so the drawer names it with its mark.
  defp compact_cause(assigns) do
    assigns =
      assign(assigns,
        at: compact_at(assigns.drawer[:at]),
        counts: compact_counts(assigns.drawer)
      )

    ~H"""
    <p
      :if={@drawer[:trigger] || @at || @counts}
      id="compact-drawer-cause"
      class="text-caption text-graphite"
    >
      <%= case @drawer[:trigger] do %>
        <% :auto -> %>
          <.harness_name harness={:claude} /> compacted on its own
        <% :manual -> %>
          After /compact
        <% _unknown -> %>
          Compacted
      <% end %>
      <span :if={@at} class="tabular-nums">{Stamp.at(@at)}</span>
      <span :if={@counts} class="tabular-nums">· {@counts} tokens</span>
    </p>
    """
  end

  defp compact_at(%DateTime{} = at), do: at

  defp compact_at(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, at, _offset} -> at
      _error -> nil
    end
  end

  defp compact_at(_at), do: nil

  @doc """
  A subagent's model and effort in words, as the harness's own picker
  reads them: "Haiku 5.5", "GPT-6.2 Sol, High" (ontic.web.threads.req.subagent_model).
  A Claude model drops the harness's name, which the thread already says.
  """
  def subagent_words(%{model: model} = item) when is_binary(model) and model != "" do
    harness =
      if String.starts_with?(model, "claude-") or model in ["fable" | Models.models(:claude)],
        do: :claude

    model_words(harness, model, item[:effort])
  end

  def subagent_words(_item), do: nil

  @doc ~s(A token count in a glance: "840", "17.2k", "1.4M".)
  def tokens(n) when n >= 1_000_000, do: "#{Float.round(n / 1_000_000, 1)}M"
  def tokens(n) when n >= 10_000, do: "#{round(n / 1_000)}k"
  def tokens(n) when n >= 1_000, do: "#{Float.round(n / 1_000, 1)}k"
  def tokens(n), do: "#{n}"

  @doc """
  A finished turn's evidence row (ontic.web.threads.req.evidence_fold): one
  quiet line under its reply naming only what the turn holds, "Evidence ·
  6 refs · 11 commands · 2 facts", a patch link that opens the turn's
  drawer. A turn Ontic started with a leading command leads with it, "Ran
  /implement · Evidence · 6 refs" (ontic.web.threads.req.slash_menu). Open,
  it reads aria-expanded.
  """
  attr :id, :string, required: true
  attr :receipt, :map, default: nil
  attr :tally, :map, required: true
  attr :command, :string, default: nil
  attr :href, :string, required: true
  attr :open, :boolean, default: false
  attr :reopen, :any, default: nil, doc: "what opens the drawer, while `href` closes the open one"

  def evidence_row(assigns) do
    ~H"""
    <.link
      id={@id}
      patch={@href}
      aria-expanded={to_string(@open)}
      aria-controls={@open && "evidence-drawer"}
      aria-current={@open && "true"}
      data-reopen={@reopen}
      data-activity-row
      class="flex min-h-(--o-control-sm) min-w-0 max-w-(--o-measure) items-center gap-2 rounded-md text-prose max-desk:min-h-(--o-hit) text-graphite underline-offset-4 hover:underline aria-expanded:underline [[data-activity=zen]_&]:hidden"
    >
      <span :if={@command} class="text-meta">{"Ran /#{@command} · "}</span>
      <.citation_mark receipt={@receipt} />
      <span class="sr-only">{evidence_label(@tally)}</span>
      <span
        :for={
          {field, icon} <- [
            refs: "hero-link-micro",
            commands: "hero-command-line-micro",
            facts: "hero-document-text-micro",
            subagents: "hero-users-micro"
          ]
        }
        :if={Map.get(@tally, field, 0) > 0}
        aria-hidden="true"
        class="inline-flex items-center gap-1 text-caption"
      >
        <.icon name={icon} class="size-4" />{@tally[field]}
      </span>
      <span :if={@tally[:plan]} aria-hidden="true" class="inline-flex items-center gap-1 text-caption">
        <.icon name="hero-queue-list-micro" class="size-4" />{OnticWeb.Components.ThreadTrustComponents.plan_end(
          @tally.plan
        )}
      </span>
    </.link>
    """
  end

  attr :id, :string, required: true
  attr :live?, :boolean, required: true
  attr :preview, :string, default: nil
  attr :text, :string, default: nil

  attr :open, :boolean,
    default: nil,
    doc: "whether it is open, where the page fetches the text on a tap; nil opens in the browser"

  @doc "What the running turn thinks: its last line, and all of it once opened."
  def thought_line(assigns) do
    ~H"""
    <div id={@id} data-entry="thought" class="min-w-0">
      <.disclosure_button
        :if={@open == nil}
        id={@id <> "-toggle"}
        controls={@id <> "-body"}
        class="group -ml-2.5 max-w-full gap-1.5 text-graphite desk:min-h-(--o-control-sm)"
      >
        <.thought_words id={@id} live?={@live?} preview={@preview} />
      </.disclosure_button>
      <.button
        :if={@open != nil}
        id={@id <> "-toggle"}
        type="button"
        intent={:tertiary}
        size="xs"
        aria-expanded={to_string(@open)}
        aria-controls={@id <> "-body"}
        phx-click="toggle_thought"
        class="group -ml-2.5 max-w-full gap-1.5 desk:min-h-(--o-control-sm)"
      >
        <.thought_words id={@id} live?={@live?} preview={@preview} />
      </.button>
      <div
        id={@id <> "-body"}
        class={[
          "max-h-64 overflow-y-auto pb-3 text-meta wrap-anywhere text-graphite",
          !@open && "hidden"
        ]}
      >
        <span :if={@text || @open == nil} class="whitespace-pre-wrap">{@text}</span>
        <span :if={@open && !@text} role="status">Loading</span>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :live?, :boolean, required: true
  attr :preview, :string, required: true

  defp thought_words(assigns) do
    ~H"""
    <.icon
      name="hero-chevron-right-micro"
      class="size-4 shrink-0 text-icon group-aria-expanded:rotate-90"
    />
    <span class="shrink-0 text-graphite">{if @live?, do: "Thinking", else: "Thoughts"}</span>
    <span
      :if={@live? && @preview not in [nil, ""]}
      id={@id <> "-preview"}
      class="min-w-0 truncate text-caption font-normal text-graphite group-aria-expanded:hidden"
    >
      · {@preview}
    </span>
    """
  end

  attr :receipt, :map, required: true

  @doc "How many facts a turn cited and how many of them changed since, on its evidence line."
  def citation_mark(assigns) do
    ~H"""
    <span
      :if={receipt?(@receipt)}
      data-citation-receipt
      class="inline-flex shrink-0 items-center gap-1 text-caption"
    >
      <span class="sr-only">
        {receipt_label(@receipt)}<span :if={@receipt.changed_context_refs != []}> · {length(@receipt.changed_context_refs)} changed in context</span>
      </span>
      <.icon :if={@receipt.cited > 0} name="hero-bookmark-micro" class="size-4" />
      {if @receipt.cited > 0, do: @receipt.cited}
      <.icon :if={@receipt.changed > 0} name="hero-arrow-path-micro" class="size-4" />
      {if @receipt.changed > 0, do: @receipt.changed}
    </span>
    """
  end

  @doc "Whether a turn's receipt has anything to mark on its evidence line."
  @spec receipt?(map() | nil) :: boolean()
  def receipt?(nil), do: false
  def receipt?(receipt), do: receipt.cited > 0 or receipt.changed > 0

  defp receipt_label(receipt) do
    count = length(receipt.changed_cited_refs)

    label =
      "#{receipt.cited} #{plural("fact", receipt.cited)} cited (#{receipt.decisions} #{plural("decision", receipt.decisions)})"

    if count > 0, do: label <> " · #{count} changed since", else: label
  end

  @doc "The files a finished run's calls edited, as `Ontic.Activity.edited/1` counts them."
  @spec turn_diff_stats(map() | nil) :: map() | nil
  def turn_diff_stats(%{calls: calls}) when is_list(calls), do: Activity.edited(calls)
  def turn_diff_stats(_run), do: nil

  @doc """
  What the last test command of a finished run came to, and whether a file
  was edited after it: `{:passed | :failed | :unread, edited_after?}`, or
  nil when the turn ran no tests (`Ontic.Activity.Tests`).
  """
  @spec turn_tests(map()) :: {Ontic.Activity.Tests.verdict(), boolean()} | nil
  def turn_tests(%{calls: calls}) do
    {after_tests, rest} =
      calls
      |> Enum.reverse()
      |> Enum.split_while(&(&1[:tests] == nil or &1[:status] == :denied))

    case rest do
      [%{tests: verdict} | _] ->
        {verdict, Enum.any?(after_tests, &(&1[:family] == :edit and &1[:status] == :completed))}

      [] ->
        nil
    end
  end

  @doc "A finished run's files and tests in words, for a linked machine's page, or nil."
  @spec outcome_words(map()) :: String.t() | nil
  def outcome_words(run) do
    stats = turn_diff_stats(run)
    tests = turn_tests(run)

    case [tests && tests_words(tests), stats && edited_words(stats)] |> Enum.filter(& &1) do
      [] -> nil
      words -> Enum.join(words, " · ")
    end
  end

  @doc "How many files `turn_diff_stats/1` counted, in words."
  @spec edited_words(%{count: pos_integer()}) :: String.t()
  def edited_words(%{count: count}), do: "Edited #{count} #{plural("file", count)}"

  defp tests_kind({:passed, false}), do: "done"
  defp tests_kind({:failed, _edited?}), do: "stuck"
  defp tests_kind(_tests), do: "quiet"

  @doc "What `turn_tests/1` found, in words."
  @spec tests_words({Ontic.Activity.Tests.verdict(), boolean()}) :: String.t()
  def tests_words({:unread, _edited?}), do: "Tests ran, result not seen"
  def tests_words({verdict, false}), do: "Last tests #{verdict}"
  def tests_words({verdict, true}), do: "Last tests #{verdict}, files edited since"

  @doc """
  What a finished turn came to, on its evidence line, here and on the page of a linked machine's
  thread: its tests, its open questions and the files it edited. With `diff` the files open the
  Diff on those alone.
  """
  attr :id, :string, required: true
  attr :tests, :any, required: true
  attr :questions, :integer, default: 0
  attr :stats, :map, required: true
  attr :diff, :boolean, required: true

  def turn_outcome(assigns) do
    ~H"""
    <ShellComponents.lamp
      :if={@tests}
      id={@id <> "-tests"}
      kind={tests_kind(@tests)}
      variant={:text}
    >
      {tests_words(@tests)}
    </ShellComponents.lamp>
    <ShellComponents.lamp
      :if={@questions > 0}
      id={@id <> "-questions"}
      kind="turn"
      variant={:text}
    >
      {"#{@questions} open #{plural("question", @questions)}"}
    </ShellComponents.lamp>
    <button
      :if={@diff && @stats}
      id={@id <> "-diff"}
      type="button"
      phx-click="open_diff_turn"
      phx-value-files={Jason.encode!(@stats.files)}
      title={Enum.join(@stats.files, "\n")}
      class="flex min-h-(--o-control-sm) min-w-0 grow basis-60 cursor-pointer items-center gap-1.5 rounded-md text-meta text-graphite hover:text-ink hover:underline max-desk:min-h-(--o-hit)"
    >
      <.turn_files stats={@stats} />
    </button>
    <span
      :if={!@diff && @stats}
      id={@id <> "-files"}
      title={Enum.join(@stats.files, "\n")}
      class="flex min-w-0 grow basis-60 items-center gap-1.5 text-meta text-graphite"
    >
      <.turn_files stats={@stats} />
    </span>
    """
  end

  attr :stats, :map, required: true

  # "Edited 3 files" with their names, which cut short before anything wraps.
  defp turn_files(assigns) do
    ~H"""
    <span class="shrink-0">
      {edited_words(@stats)}
    </span>
    <span class="min-w-0 truncate font-mono text-caption">
      {Enum.map_join(@stats.files, ", ", &Path.basename/1)}
    </span>
    <span class="shrink-0 font-mono text-caption">
      <span :if={@stats.adds > 0} class="text-diff-add-ink">+{@stats.adds}</span>
      <span :if={@stats.dels > 0} class="text-diff-del-ink">-{@stats.dels}</span>
    </span>
    """
  end

  @doc ~s(What an evidence row says: "Evidence · 6 refs · 1 subagent · 11 commands", naming only what the turn holds.)
  @spec evidence_label(map()) :: String.t()
  def evidence_label(%{refs: refs, commands: commands, facts: facts} = tally) do
    subagents = Map.get(tally, :subagents, 0)

    [{refs, "ref"}, {subagents, "subagent"}, {commands, "command"}, {facts, "fact"}]
    |> Enum.reject(&(elem(&1, 0) == 0))
    |> Enum.map(fn {n, noun} -> "#{n} #{plural(noun, n)}" end)
    |> then(
      &(&1 ++
          if(plan = tally[:plan],
            do: [OnticWeb.Components.ThreadTrustComponents.plan_end(plan)],
            else: []
          ))
    )
    |> then(&Enum.join(["Evidence" | &1], " · "))
  end

  @doc """
  A finished turn's drawer (ontic.web.threads.req.evidence_fold), in
  `Surfaces.sheet/1`: over the page from its right edge on the desk, a sheet
  at the 92 percent detent on the phone. It lists citations, sources,
  copyable details and written facts before subagents and work.
  Escape returns from a file or call to the list, then closes the drawer.

  `run` is the turn's :run entry with its holds attached, `detail` the
  call open inside the drawer or nil, `href` turns a call id into its link
  inside the drawer, `back` is the list's path and `close` the page's.
  `subagent` is the subagent transcript open inside the drawer, which
  `subagent_parts/1` draws with Back as a call's detail does, and
  `subagent_href` turns a subagent's id into the link that opens it.
  """
  attr :links, :map, default: nil
  attr :tickets, :map, default: %{}
  attr :domain_focus, :any, default: :all
  attr :remote, :any, default: nil
  attr :preview, :map, default: nil
  attr :run, :map, required: true
  attr :plan, :list, default: [], doc: "the step list of a turn that still runs"
  attr :started, :integer, default: 0, doc: "as `ThreadTrustComponents.inspector_work/1` has it"
  attr :thread, :map, default: nil
  attr :facts, :map, default: %{}
  attr :detail, :map, default: nil
  attr :subagent, :map, default: nil
  attr :subagent_href, :any, default: nil
  attr :href, :any, required: true
  attr :back, :string, required: true
  attr :close, :string, required: true
  attr :all, :any, default: nil, doc: "what leads to the list of all turns"
  attr :tabs, :list, default: nil, doc: "the tabs of Logs (`Inspector.all/1`)"
  attr :phone_tabs, :map, default: nil, doc: "the phone's tab row (`ThreadPanel.phone_tabs/1`)"

  def evidence_drawer(assigns) do
    run = assigns.run
    {sources, copies} = EvidenceSource.rows(Map.get(run, :evidence, []), assigns)
    calls = Entries.evidence_calls(run)

    assigns =
      assign(assigns,
        calls: calls,
        subagents: Map.get(run, :subagents, []),
        jobs: Map.get(run, :jobs, []),
        refs: Entries.run_refs(run),
        sources: sources,
        copies: copies,
        holds: Map.get(run, :holds, %{}),
        since: Map.get(run, :since) || run.at,
        asked: assigns.remote && get_in(assigns.remote, [:activity, :helpers])
      )

    ~H"""
    <.sheet
      id="evidence-drawer"
      class="o-inspector"
      keep="#usage-rings, #toolbar-rings"
      stand_in="panel-opening"
      close={if @detail || @subagent || @preview, do: JS.patch(@back), else: leave_logs(@close)}
      back={!!(@detail || @subagent || @preview)}
      desk={:drawer}
      detents={[:large, :medium]}
      key={@run.id}
      pad={false}
      role="dialog"
      aria-labelledby={
        cond do
          @detail -> "call-detail-title"
          @subagent -> "subagent-drawer-title"
          @preview -> "file-title"
          true -> "evidence-drawer-title"
        end
      }
    >
      <OnticWeb.ThreadPanel.phone_tabs
        :if={@phone_tabs}
        id="logs-panel-tabs"
        tab="logs"
        {@phone_tabs}
      />
      <OnticWeb.Inspector.tabs
        tab="evidence"
        only={@tabs}
        close_id="evidence-close"
        close={leave_logs(@close)}
      />
      <%= cond do %>
        <% @detail -> %>
          <.detail_parts detail={@detail} close={@close} back={@back} />
        <% @subagent -> %>
          <.subagent_parts
            drawer={@subagent}
            close={@close}
            back={workflow_back(@subagent, @subagent_href, @back)}
            href={@subagent_href}
          />
        <% @preview -> %>
          <header class="flex shrink-0 items-center gap-2 px-3 py-2">
            <.button
              id="file-back"
              phx-click={JS.focus(to: "#evidence-drawer")}
              patch={@back}
              intent={:tertiary}
              size="xs"
              class="o-ghost"
            >
              <.icon name="hero-chevron-left-micro" class="size-4" /> Back
            </.button>
            <h2 id="file-title" class="min-w-0 truncate text-body font-semibold text-ink">
              {@preview.file.name}
            </h2>
          </header>
          <div id="file-body" class="md-prose min-h-0 min-w-0 flex-1 overflow-auto px-4 pb-safe-sheet">
            <p :if={!@preview.result} id="file-loading" role="status">Loading excerpt…</p>
            <.file_block
              :if={@preview.result}
              block={shown_file(@preview.file, "file-excerpt", @preview.result, nil)}
            />
          </div>
        <% true -> %>
          <header class="flex shrink-0 items-center gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
            <.icon_button
              :if={@all}
              id="evidence-all"
              icon="hero-chevron-left-mini"
              label="All turns"
              phx-click={@all}
              class="-ml-2"
            />
            <.agent_mark :if={@thread} mark={@thread.mark} size={20} harness={mark_harness(@thread)} />
            <h2
              id="evidence-drawer-title"
              class="min-w-0 flex-1 truncate text-body leading-body-sm font-semibold text-ink"
            >
              {@thread && @thread.name}<span :if={@since} class="font-normal text-graphite">, {Stamp.stamp(@since)}</span>
            </h2>
          </header>
          <div
            id="evidence-drawer-body"
            class="grid min-h-0 min-w-0 flex-1 content-start gap-5 overflow-y-auto overscroll-contain px-4 pt-3 pb-safe-sheet"
          >
            <OnticWeb.Components.ThreadTrustComponents.plan_bar
              :if={@plan != []}
              id="activity-plan-bar"
              steps={@plan}
            />
            <OnticWeb.Components.ThreadTrustComponents.plan_kept
              :if={@plan == [] and @run[:plan] not in [nil, []]}
              id="activity-plan"
              steps={@run.plan}
            />
            <%!-- What the link does not carry (ontic.web.threads.req.linked_header). --%>
            <% missing = if @remote, do: missing(@remote, @subagent_href, @asked), else: [] %>
            <p
              :if={missing != []}
              id="activity-elsewhere"
              class="order-last text-caption text-graphite"
            >
              {elsewhere(@remote, missing)}
            </p>
            <OnticWeb.Components.ThreadTrustComponents.started_row count={@started} />
            <.linked_helpers
              :if={@asked}
              instance={@remote.instance}
              helpers={@asked}
              stop_all={"stop_started" in (@remote.thread[:takes] || [])}
            />
            <section :if={@run[:receipt]} id="citation-receipt" class="grid min-w-0 gap-1">
              <% receipt = @run.receipt %>
              <h3 class="text-meta font-semibold text-ink">{receipt_label(receipt)}</h3>
              <.source_facts
                refs={receipt.cited_refs}
                changed={receipt.changed_cited_refs}
                facts={@facts}
                id="cited"
              />
              <p :if={receipt.cited_only} id="citation-cited-only" class="text-meta text-graphite">
                Facts it did not cite are kept for {Ontic.Turns.Evidence.uncited_days()} days.
              </p>
              <details
                :if={!receipt.cited_only}
                id="citation-context"
                class="min-w-0 text-meta text-graphite"
              >
                <summary class="cursor-pointer py-2 max-desk:min-h-(--o-hit)">
                  How the agent knew<span :if={receipt.changed_context_refs != []}> · {length(receipt.changed_context_refs)} changed in context</span>
                </summary>
                <p>
                  <span data-brief>{receipt.brief}</span>
                  in brief · <span data-retained>{receipt.retained}</span>
                  retained · <span data-read>{receipt.read}</span>
                  read
                </p>
                <p :if={receipt.context_refs != []} class="mt-2">Other facts in context</p>
                <.source_facts
                  refs={receipt.context_refs}
                  changed={receipt.changed_context_refs}
                  facts={@facts}
                  id="context"
                />
              </details>
            </section>
            <section
              :if={@sources != [] or @copies != []}
              id="evidence-refs"
              class="grid min-w-0 gap-1"
            >
              <h3 class="text-caption font-semibold text-graphite">
                Sources · {length(@sources) + length(@copies)}
              </h3>
              <div
                :for={item <- @sources}
                id={item.id}
                class="grid min-w-0 gap-1 border-t border-line py-2 text-meta wrap-anywhere"
              >
                <span :if={item.what} class="text-ink-2">{plain(item.what)}</span>
                <div class={["min-w-0", elem(item.action, 0) in [:entity, :ticket] && "md-prose"]}>
                  <%= case item.action do %>
                    <% {:facts,refs} -> %>
                      <.source_facts refs={refs} facts={@facts} id={item.id} />
                    <% {:entity,entity} -> %>
                      <.entity_ref entity={entity} id={item.id <> "-link"} label={entity.name} />
                    <% {:ticket,ref,ticket} -> %>
                      <.ticket_ref ref={ref} ticket={ticket} id={item.id <> "-ticket"} />
                    <% {:external,url} -> %>
                      <.link
                        href={url}
                        target="_blank"
                        rel="noopener noreferrer"
                        class="inline-flex items-center text-ink underline underline-offset-4 max-desk:min-h-(--o-hit)"
                      >
                        {item.label} <.icon name="hero-arrow-up-right-micro" class="size-4" />
                      </.link>
                    <% {:file,_} -> %>
                      <.link
                        phx-click={JS.focus(to: "#evidence-drawer")}
                        patch={@back <> "&file=#{item.index}"}
                        class="inline-flex items-center font-mono text-ink underline underline-offset-4 max-desk:min-h-(--o-hit)"
                      >
                        {item.label}
                      </.link>
                  <% end %>
                </div>
              </div>
              <details :if={@copies != []} id="copy-details" class="min-w-0">
                <summary class="cursor-pointer py-2 text-meta text-graphite max-desk:min-h-(--o-hit)">
                  Copy details · {length(@copies)}
                </summary>
                <ul class="grid min-w-0 border-t border-line">
                  <li
                    :for={item <- @copies}
                    id={item.id}
                    class="flex min-w-0 items-start gap-2.5 border-b border-line py-2"
                  >
                    <span class="grid min-w-0 flex-1 gap-0.5">
                      <span :if={item.what} class="text-body-sm text-ink">{plain(item.what)}</span>
                      <code
                        class={[
                          "font-mono wrap-anywhere",
                          if(item.what, do: "text-caption text-graphite", else: "text-meta text-ink")
                        ]}
                        phx-no-format
                      ><%= for part <- breaks(item.ref) do %>{part}<wbr /><% end %></code>
                    </span>
                    <.button
                      id={item.id <> "-copy"}
                      type="button"
                      intent={:tertiary}
                      size="xs"
                      data-copy={item.ref}
                      aria-label={"Copy " <> item.ref}
                      class="o-ghost shrink-0"
                    >
                      <.icon name="hero-document-duplicate-micro" class="size-3.5" />
                      <span data-copy-label>Copy</span>
                    </.button>
                  </li>
                </ul>
              </details>
            </section>
            <section :if={@refs != []} id="evidence-facts" class="grid min-w-0 gap-2">
              <h3 class="text-caption font-semibold text-graphite">Facts written</h3>
              <div class="flex min-w-0 flex-wrap gap-3">
                <FactComponents.chip
                  :for={ref <- @refs}
                  ref={ref}
                  id={"evidence-fact-" <> ref}
                  fact={@facts[ref] && @facts[ref].fact}
                  href={@facts[ref] && @facts[ref].href}
                  patch={@facts[ref] && @facts[ref][:patch] == true}
                  label={fact_label(@facts[ref])}
                  now={replacement_value(@facts[ref])}
                  glyph={fact_glyph(@facts[ref])}
                />
              </div>
            </section>
            <section :if={@subagents != []} id="evidence-subagents" class="grid min-w-0 gap-1">
              <h3 class="text-caption font-semibold text-graphite">
                Subagents · {length(@subagents)}
              </h3>
              <ol class="grid min-w-0 border-t border-line">
                <.evidence_subagent
                  :for={item <- @subagents}
                  item={item}
                  href={@subagent_href && @subagent_href.(item.work_id)}
                />
              </ol>
            </section>
            <OwnWorkComponents.section items={@jobs} href={@subagent_href} />
            <section :if={@calls != []} id="evidence-work" class="grid min-w-0 gap-1">
              <h3 class="text-caption font-semibold text-graphite">
                Work<span :if={@run[:done?] == false}> · In progress</span>
              </h3>
              <p
                :if={@run[:done?] != false}
                class="flex min-w-0 items-start gap-2 text-meta font-semibold text-ink-2"
              >
                <span class="min-w-0 flex-1">{Activity.run_text(@calls)}</span>
                <span class="shrink-0 text-caption font-normal whitespace-nowrap text-graphite tabular-nums">
                  <.run_meta calls={@calls} />
                </span>
              </p>
              <.turn_steps run={@run} calls={@calls} href={@href} />
            </section>
          </div>
      <% end %>
    </.sheet>
    """
  end

  attr :run, :map, required: true
  attr :calls, :list, required: true
  attr :href, :any, required: true, doc: "turns a call's id into the link that opens it"

  # What a turn did, call by call, with what a script ran under the script.
  defp turn_steps(assigns) do
    assigns = assign(assigns, :holds, Map.get(assigns.run, :holds, %{}))

    ~H"""
    <.activity_fold id={"evidence-work-" <> @run.id} calls={@calls}>
      <%= for {call, inner} <- script_groups(@calls) do %>
        <.call_line
          call={call}
          href={@href}
          owner={Map.get(call, :owner?, false) and Map.has_key?(@holds, call.call_id)}
          hold={@holds[call.call_id]}
          fold
        />
        <div
          :if={inner != []}
          id={"script-" <> call.call_id <> "-calls"}
          role="group"
          aria-label="Calls the script ran"
          class="ml-3 min-w-0 border-l border-line pl-2"
        >
          <.call_line
            :for={call <- inner}
            call={call}
            href={@href}
            owner={Map.get(call, :owner?, false) and Map.has_key?(@holds, call.call_id)}
            hold={@holds[call.call_id]}
            fold
          />
        </div>
      <% end %>
    </.activity_fold>
    """
  end

  @turns 30

  @doc """
  The newest of the turns `runs` that left something to show, and up to 30 before it, the
  newest first. `now` is the one that runs.
  """
  @spec turns(%{String.t() => map()}, map() | nil) :: {map() | nil, [map()]}
  def turns(runs, now \\ nil) do
    done =
      runs
      |> Map.values()
      |> Enum.filter(&(&1.id != now[:id] and told?(&1)))
      |> Enum.sort_by(&(&1.at || ~U[1970-01-01 00:00:00Z]), {:desc, DateTime})

    {newest, older} =
      case {now, done} do
        {nil, [%{calls: _} = newest | older]} -> {newest, older}
        _told_or_linked -> {now, done}
      end

    {newest, Enum.take(older, @turns)}
  end

  # A turn of a linked thread brings its tally, and its calls stay there.
  defp told?(%{tally: tally} = run), do: tally != nil or receipt?(run[:receipt])
  defp told?(run), do: Entries.tally(run) != nil or receipt?(run[:receipt])

  attr :newest, :map, default: nil, doc: "the newest turn with its calls, which stands open"
  attr :older, :list, default: [], doc: "the turns before it (`turns/2`)"
  attr :href, :any, required: true, doc: "turns a turn's id into the link that opens it"

  attr :call_href, :any,
    required: true,
    doc: "turns a turn's id and a call's id into the link that opens the call"

  @doc """
  The turns of a thread in Activity (ontic.web.threads.req.activity_turns): the newest one open
  with its steps, and each one before it as a line that opens it.
  """
  def activity_turns(assigns) do
    assigns = assign(assigns, :calls, if(run = assigns.newest, do: steps(run)))

    ~H"""
    <section
      :if={@newest || @older != []}
      id="activity-turns"
      aria-labelledby="activity-turns-title"
      class="grid min-w-0 grid-cols-1 gap-1"
    >
      <div class="flex min-h-(--o-control-sm) items-center gap-2">
        <h3
          id="activity-turns-title"
          class="min-w-0 flex-1 truncate text-meta font-semibold text-graphite"
        >
          {cond do
            !@newest -> "Turns"
            @newest[:done?] == false -> "This turn"
            true -> "Latest turn"
          end}<span :if={@newest && @newest.at} class="font-normal">, {Stamp.stamp(@newest[:since] || @newest.at)}</span>
        </h3>
        <.button
          :if={@newest}
          id="activity-turn-open"
          size="xs"
          intent={:tertiary}
          patch={@href.(@newest.id)}
        >
          Open turn
        </.button>
      </div>
      <p :if={@calls == []} class="text-meta text-graphite">It ran no steps.</p>
      <.turn_steps
        :if={@calls not in [nil, []]}
        run={@newest}
        calls={@calls}
        href={&@call_href.(@newest.id, &1)}
      />
      <ol
        :if={@older != []}
        id="activity-older"
        aria-label="Turns before it"
        class="mt-2 grid min-w-0 grid-cols-1 border-t border-line"
      >
        <li :for={run <- @older} class="min-w-0 border-b border-line">
          <.link
            id={"activity-turn-" <> run.id}
            patch={@href.(run.id)}
            class="o-row-link -mx-2 flex min-w-0 items-center gap-2 rounded-md px-2 py-2 transition-colors duration-(--o-dur-fast) hover:bg-hover"
          >
            <% calls = steps(run) %>
            <span class="grid min-w-0 flex-1 gap-0.5">
              <span class="truncate text-body-sm text-ink">{turn_words(run, calls)}</span>
              <span class="truncate text-caption text-graphite tabular-nums">
                {at_steps(run, calls)}<.run_meta calls={calls} lead=" · " />
              </span>
            </span>
            <.icon name="hero-chevron-right-micro" class="size-4 shrink-0 text-icon" />
          </.link>
        </li>
      </ol>
      <.button
        id="activity-earlier"
        size="sm"
        intent={:tertiary}
        class="mt-1 w-fit"
        aria-haspopup="dialog"
        aria-controls="turn-index"
        phx-click={open_sheet("turn-index")}
      >
        Jump to an earlier turn
      </.button>
    </section>
    """
  end

  defp steps(%{calls: _} = run), do: Entries.evidence_calls(run)
  defp steps(_linked), do: []

  defp turn_words(run, []) do
    case run[:tally] || (run[:calls] && Entries.tally(run)) do
      nil -> run[:label] || "Cited facts"
      tally -> tally |> evidence_label() |> String.replace_prefix("Evidence · ", "")
    end
  end

  # The step that failed, else the first that is not routine, in the words of its own line.
  defp turn_words(_run, calls) do
    ran = calls |> Activity.named() |> Enum.filter(&Activity.ran?/1)

    case Enum.find(ran, &(&1.status == :failed)) || Enum.find(ran, &(not routine?(&1))) do
      nil -> Activity.run_text(calls)
      call -> step_words(call)
    end
  end

  # When it ran, and how many steps the thread counts for it when one alone is named.
  defp at_steps(run, calls) do
    steps = calls |> Activity.named() |> length()

    [run.at && Stamp.stamp(run.at), steps > 1 && "#{steps} steps"]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  # A described command reads as its description, and its line adds the command itself.
  defp step_words(%{shell?: true, said: "" <> _} = call), do: Activity.verb(call)
  defp step_words(call), do: Activity.words(call)

  @doc """
  Leaves Logs for the address `to`, on which no turn is open. The diff can wait under the turn,
  and it closes too.
  """
  @spec leave_logs(String.t()) :: JS.t()
  def leave_logs(to), do: JS.push("close_diff") |> JS.patch(to)

  attr :id, :string, required: true
  attr :refs, :list, required: true
  attr :changed, :list, default: []
  attr :facts, :map, required: true

  defp source_facts(assigns) do
    ~H"""
    <div :if={@refs != []} id={@id <> "-facts"} class="flex min-w-0 flex-wrap gap-2">
      <span :for={ref <- @refs} class="min-w-0 wrap-anywhere">
        <FactComponents.chip
          id={@id <> "-" <> ref}
          ref={ref}
          fact={@facts[ref] && @facts[ref].fact}
          href={@facts[ref] && @facts[ref].href}
          patch={@facts[ref] && @facts[ref][:patch] == true}
          label={fact_label(@facts[ref])}
          now={replacement_value(@facts[ref])}
          glyph={fact_glyph(@facts[ref])}
        />
        <span :if={ref in @changed} data-changed class="text-caption text-graphite">Changed</span>
      </span>
    </div>
    """
  end

  # One subagent in a turn's drawer: its name and state, then its type,
  # time, tool count and tokens, then what it reported. With `href` it is a
  # link that opens its transcript in the drawer.
  attr :item, :map, required: true
  attr :href, :string, default: nil

  defp evidence_subagent(assigns) do
    item = assigns.item
    uses = item.tool_uses || 0

    meta =
      Enum.reject(
        [
          item.agent_type,
          (model = subagent_words(item)) && {:desk, model},
          item.status != :running && Activity.duration(item.duration_ms),
          uses > 0 && "#{uses} #{plural("tool", uses)}",
          (item.tokens || 0) > 0 && "#{tokens(item.tokens)} tokens"
        ],
        &(&1 in [nil, false])
      )

    assigns = assign(assigns, meta: meta_parts(meta))

    ~H"""
    <li
      id={"evidence-subagent-" <> @item.work_id}
      data-status={@item.status}
      class="min-w-0 border-b border-line"
    >
      <.link
        :if={@href}
        id={"evidence-subagent-" <> @item.work_id <> "-open"}
        patch={@href}
        class="o-row-link -mx-2 flex min-w-0 items-center gap-2 rounded-md px-2 py-2 transition-colors duration-(--o-dur-fast) hover:bg-hover"
      >
        <.evidence_subagent_parts item={@item} meta={@meta} />
        <.icon name="hero-chevron-right-micro" class="size-3.5 shrink-0 text-icon" />
      </.link>
      <div :if={!@href} class="flex min-w-0 py-2">
        <.evidence_subagent_parts item={@item} meta={@meta} />
      </div>
    </li>
    """
  end

  # Each fact with the dot before it: a desk-only fact (the model) hides
  # with its dot on the phone, and a fact after it alone takes a desk-only
  # dot, so the phone never leads with one.
  defp meta_parts(meta) do
    {parts, _shown} =
      Enum.map_reduce(meta, {false, false}, fn
        {:desk, words}, {phone?, desk?} ->
          {{words, if(phone? or desk?, do: " · ", else: ""), true}, {phone?, true}}

        words, {phone?, desk?} ->
          sep =
            cond do
              phone? -> " · "
              desk? -> :desk
              true -> ""
            end

          {{words, sep, false}, {true, desk?}}
      end)

    parts
  end

  attr :item, :map, required: true
  attr :meta, :list, required: true

  defp evidence_subagent_parts(assigns) do
    ~H"""
    <span class="grid min-w-0 flex-1 gap-0.5">
      <span class="flex min-w-0 items-center gap-2">
        <span class="min-w-0 flex-1 truncate text-body-sm font-semibold text-ink">
          {@item.name || "Subagent"}
        </span>
        <span class="flex shrink-0 items-center gap-2">
          <ShellComponents.lamp kind={subagent_lamp(@item.status)} variant={:text}>
            {subagent_word(@item.status)}
          </ShellComponents.lamp>
          <.clock
            :if={@item.status == :running}
            id={"evidence-subagent-" <> @item.work_id <> "-clock"}
            since={@item.started_at}
            class="text-caption font-semibold text-live-ink"
          />
        </span>
      </span>
      <span
        :if={@meta != []}
        class="text-caption text-graphite tabular-nums"
        phx-no-format
      ><%= for {words, sep, desk?} <- @meta do %><span :if={desk?} data-model class="max-desk:hidden">{sep}{words}</span><span :if={!desk?}><span :if={sep == :desk} class="max-desk:hidden"> · </span>{if sep == " · ", do: sep}{words}</span><% end %></span>
      <span :if={@item.summary} class="line-clamp-2 text-meta text-ink-2 wrap-anywhere">
        {@item.summary}
      </span>
    </span>
    """
  end

  defp subagent_lamp(:running), do: "live"
  defp subagent_lamp(:completed), do: "done"
  defp subagent_lamp(:failed), do: "stuck"
  defp subagent_lamp(_stopped), do: "quiet"

  defp subagent_word(:running), do: "Running"
  defp subagent_word(:completed), do: "Done"
  defp subagent_word(:failed), do: "Failed"
  defp subagent_word(_stopped), do: "Stopped"

  @doc """
  A subagent's transcript on its own (ontic.web.threads.req.subagent_transcript),
  opened from its row in the strip: in `Surfaces.sheet/1`, 360 px over the
  page from the right edge on the desk and a sheet at the 92 percent detent
  on the phone. Escape, the X, a drag down and a scrim tap close it through
  `close`. From a turn's drawer the same parts draw inside
  `evidence_drawer/1`, with Back to its list.
  """
  attr :drawer, :map, required: true
  attr :close, :string, required: true
  attr :href, :any, default: nil, doc: "turns an id into the link that opens it"

  def subagent_drawer(assigns) do
    ~H"""
    <.sheet
      id="subagent-drawer"
      close={JS.patch(@close)}
      desk={:drawer}
      detents={[:large]}
      key={@drawer.work_id}
      pad={false}
      role="dialog"
      aria-labelledby="subagent-drawer-title"
    >
      <.subagent_parts
        drawer={@drawer}
        close={@close}
        back={@href && workflow_back(@drawer, @href, nil)}
        href={@href}
      />
    </.sheet>
    """
  end

  attr :drawer, :map, required: true
  attr :close, :string, required: true
  attr :back, :string, default: nil, doc: "the evidence list's path, inside the drawer"
  attr :href, :any, default: nil, doc: "turns a workflow agent's id into its link"

  @doc """
  A subagent transcript's head and body. The head reads its name, its
  state in words, then its type, time, tool count and tokens, with Refresh
  while it runs and Close. The body says it is loading; or, with nothing
  saved yet, its summary and what comes next; or a failure with Retry and
  Diagnose; or the transcript: the brief, each reply in the thread's prose
  and each call one line that opens to its input and output, clipped.
  `drawer` is `%{work_id, state, messages, truncated?, error, meta}`, its
  `meta` the subagent's record or nil.
  """
  def subagent_parts(assigns) do
    drawer = assigns.drawer
    meta = drawer[:meta] || %{}
    own = if Map.get(meta, :kind, :subagent) != :subagent, do: meta
    status = Map.get(meta, :status)
    uses = Map.get(meta, :tool_uses) || 0
    tokens = Map.get(meta, :tokens) || 0

    facts =
      Enum.reject(
        [
          Map.get(meta, :agent_type),
          status not in [nil, :running] && Activity.duration(Map.get(meta, :duration_ms)),
          uses > 0 && "#{uses} #{plural("tool", uses)}",
          tokens > 0 && "#{tokens(tokens)} tokens"
        ],
        &(&1 in [nil, false, ""])
      )

    assigns =
      assign(assigns,
        own: own,
        state: status && OwnWorkComponents.state(meta),
        meta: meta,
        status: status,
        running?: status == :running,
        model: subagent_words(%{model: meta[:model] || drawer[:model], effort: meta[:effort]}),
        facts: if(own, do: Enum.uniq(OwnWorkComponents.facts(own) ++ facts), else: facts),
        summary: Map.get(meta, :summary) || Map.get(meta, :answer),
        messages: transcript_lines(drawer.messages)
      )

    ~H"""
    <div :if={@back} class="shrink-0 px-2 pt-1 desk:pt-2">
      <.button id="subagent-back" patch={@back} intent={:tertiary} size="xs" class="o-ghost">
        <.icon name="hero-chevron-left-micro" class="size-3.5" />
        {if @meta[:workflow_id], do: "Workflow", else: "Evidence"}
      </.button>
    </div>
    <header
      id="subagent-drawer-head"
      class="flex shrink-0 items-start gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-4"
    >
      <.agent_mark :if={@drawer[:parent]} mark={@drawer.parent.mark} size={24} />
      <div class="grid min-w-0 flex-1 gap-0.5">
        <h2
          id="subagent-drawer-title"
          class="text-body leading-body-sm font-semibold text-ink wrap-anywhere"
        >
          {if @own, do: OwnWorkComponents.title(@own), else: @meta[:name] || "Subagent"}
        </h2>
        <p
          id="subagent-drawer-caption"
          class="flex min-w-0 flex-wrap items-center gap-x-2 text-caption text-graphite tabular-nums"
        >
          <ShellComponents.lamp :if={@state} kind={elem(@state, 0)} variant={:text}>
            {elem(@state, 1)}
          </ShellComponents.lamp>
          <.clock
            :if={@running? and @meta[:started_at] != nil and @meta[:kind] not in [:timer, :loop]}
            id="subagent-drawer-clock"
            since={@meta.started_at}
            class="font-semibold text-live-ink"
          />
          <ShellComponents.badge :if={@model not in [nil, ""]} tone={:quiet}>
            {@model}
          </ShellComponents.badge>
          <span :if={@facts != []} class="min-w-0">{Enum.join(@facts, " · ")}</span>
        </p>
      </div>
      <.icon_button
        :if={@running? and (@own == nil or OwnWorkComponents.output?(@own))}
        id="subagent-refresh"
        icon="hero-arrow-path"
        label={if @own, do: "Refresh output", else: "Refresh transcript"}
        phx-click="refresh_subagent"
        class="-mt-2"
      />
      <.icon_button
        patch={@close}
        id="subagent-close"
        icon="hero-x-mark"
        label="Close"
        class="-mt-2 -mr-2"
      />
    </header>
    <div
      id="subagent-drawer-body"
      data-state={@drawer.state}
      class="grid min-h-0 min-w-0 flex-1 content-start gap-3 overflow-y-auto overscroll-contain px-4 pt-3 pb-safe-sheet text-meta text-ink-2"
    >
      <p :if={@meta[:agent_type] == "Swarm worker"} id="subagent-board" class="text-graphite">
        This agent talks to the others on the program's own board. Ontic cannot see that board.
      </p>
      <%= case @drawer.state do %>
        <% :loading -> %>
          <p id="subagent-loading" class="flex items-center gap-2 text-graphite" aria-busy="true">
            <.spinner /> {if @own, do: "Loading", else: "Loading transcript"}
          </p>
        <% state when @own != nil and state != :error -> %>
          <OwnWorkComponents.body item={@own} drawer={@drawer} href={@href} />
        <% :error -> %>
          <.failure
            id="subagent-failure"
            failure={
              %{
                what: "A subagent's transcript",
                error: @drawer.error,
                records: [{"subagent", @drawer.work_id}, {"thread", @drawer[:thread]}],
                modules: ["Ontic.Harness.Subagent", "OnticWeb.ThreadLive"],
                there: @drawer[:there]
              }
            }
            linked={@drawer[:linked?] == true and @drawer[:there] == nil}
          >
            {@drawer.error}
            <:retry>
              <.button id="subagent-retry" size="sm" phx-click="refresh_subagent">Retry</.button>
            </:retry>
          </.failure>
        <% state when state in [:unavailable, :empty] -> %>
          <p :if={@summary} id="subagent-summary" class="text-body-sm text-ink wrap-anywhere">
            {@summary}
          </p>
          <p id="subagent-unavailable" class="text-graphite">
            {if(@running?,
              do: "The transcript shows here once the subagent saves it.",
              else: "No saved transcript for this subagent."
            )}
          </p>
          <div :if={@running?}>
            <.button
              id="subagent-check"
              type="button"
              size="sm"
              intent={:secondary}
              phx-click="refresh_subagent"
            >
              <.icon name="hero-arrow-path-micro" class="size-4" /> Refresh transcript
            </.button>
          </div>
        <% :ok -> %>
          <p :if={@drawer.truncated?} id="subagent-truncated" class="text-caption text-graphite">
            Showing the latest part of a longer transcript.
          </p>
          <ol id="subagent-messages" class="grid min-w-0 gap-4">
            <li
              :for={{message, label, i} <- @messages}
              id={"subagent-message-#{i}"}
              data-role={message.role}
              class="grid min-w-0 gap-1.5"
            >
              <p :if={label} class="text-caption font-semibold text-graphite">{label}</p>
              <div
                :if={message.text != ""}
                class={["md-prose min-w-0 text-ink wrap-anywhere", prompt_box(message.role)]}
              >
                {raw(Markdown.to_html(message.text, from: PageLinks.from()))}
              </div>
              <div :if={message.tools != []} class="grid min-w-0">
                <.subagent_tool
                  :for={{tool, j} <- Enum.with_index(message.tools)}
                  id={"subagent-message-#{i}-tool-#{j}"}
                  tool={tool}
                />
              </div>
            </li>
          </ol>
      <% end %>
    </div>
    """
  end

  # Back from a workflow's agent goes to its workflow.
  defp workflow_back(%{meta: %{workflow_id: id}}, href, _list) when is_function(href, 1),
    do: href.(id)

  defp workflow_back(_drawer, _href, list), do: list

  # A prompt sits in a well box so it reads apart from the replies.
  defp prompt_box(:user), do: "rounded-md bg-well px-3 py-2"
  defp prompt_box(_role), do: nil

  # Each message with the label it reads under: the first prompt is the
  # brief, a later one a prompt, and a run of replies reads "Subagent" once.
  defp transcript_lines(messages) do
    messages
    |> Enum.with_index()
    |> Enum.map_reduce({false, nil}, fn {message, i}, {briefed?, last} ->
      label =
        case message.role do
          :user -> if(briefed?, do: "Prompt", else: "Brief")
          _assistant -> if(last != :assistant, do: "Subagent")
        end

      {{message, label, i}, {briefed? or message.role == :user, message.role}}
    end)
    |> elem(0)
  end

  attr :id, :string, required: true
  attr :tool, :map, required: true

  # One call in a transcript: what it did in words, failed in stuck-ink
  # with its icon and word, opening to its input as rows and its output.
  defp subagent_tool(assigns) do
    tool = assigns.tool
    words = Activity.call(tool[:name], tool[:input])
    output = tool[:output]

    assigns =
      assign(assigns,
        words: words,
        failed?: tool[:error] == true,
        output: if(is_binary(output) and output != "", do: output)
      )

    ~H"""
    <details id={@id} data-failed={@failed? && "true"} class="group/tool min-w-0">
      <summary class="o-ghost flex min-h-(--o-hit) cursor-pointer list-none items-center gap-2 rounded-sm text-meta text-ink-2 hover:bg-hover desk:min-h-(--o-control-xs) [&::-webkit-details-marker]:hidden">
        <.icon
          name={if(@failed?, do: "hero-exclamation-circle-micro", else: @words.icon)}
          class={["size-4 shrink-0", if(@failed?, do: "text-stuck-ink", else: "text-icon")]}
        />
        <span class="min-w-0 flex-1 truncate">
          {@words.verb}<span :if={@words[:target]} class="text-graphite">
            {" "}<code
              :if={@words[:mono?]}
              class="font-mono text-code"
            >{@words.target}</code><span :if={!@words[:mono?]}>{@words.target}</span>
          </span>
        </span>
        <span :if={@failed?} class="shrink-0 text-caption font-semibold text-stuck-ink">Failed</span>
        <.icon
          name="hero-chevron-down-micro"
          class="size-3.5 shrink-0 text-icon group-open/tool:rotate-180"
        />
      </summary>
      <div class="grid min-w-0 gap-2 pt-1 pb-2 pl-6">
        <.asked id={@id <> "-input"} name={@tool[:name]} input={@tool[:input]} words={@words} />
        <section :if={@output} id={@id <> "-output"} class="grid min-w-0 gap-1.5">
          <p class="text-caption font-semibold text-graphite">Output</p>
          <pre class="max-h-64 overflow-y-auto rounded-md bg-well px-3 py-2 font-mono text-caption whitespace-pre-wrap text-ink wrap-anywhere">{@output}</pre>
        </section>
      </div>
    </details>
    """
  end

  # A reference in pieces, each ending after a / . _ or ::, so a long path
  # breaks where it reads, and an id with none of them wraps anywhere.
  defp breaks(ref), do: String.split(ref, ~r{(?<=::|[/._])}, trim: true)

  # What an Evidence item shows, as plain words: its inline code marks and
  # bold dropped, since the drawer shows the reference itself under it.
  defp plain(what), do: what |> String.replace("**", "") |> String.replace("`", "")

  ## Activity

  @doc """
  A run of tool calls as one quiet line (ontic.web.threads.req.one_line_tool_rows):
  the summary of a `<details>` whose glyph, sentence, meta and chevron come
  from `Ontic.Activity`. A done run reads its clauses ("Checked Jira,
  searched the graph, and 3 more steps") with "1 failed" and its time; an
  open run is the live line, one row that never changes height, with the
  oldest running call ("Searching Slack messages") or "Thinking" and a
  count and clock. One folded call draws its call line in place of the run
  line; none draws nothing. Opened, it lists a call line per call on a
  rail, each a link that patches ?call=. Under the line: the facts its
  calls wrote as chips, each call that owns an ask or hold as its owner
  line with the object right under it, and once the turn ended on a failed
  call, that call's pinned line. The open state survives every patch.

  `run` is an `OnticWeb.ThreadLive.Entries` :run entry. `holds` maps a
  call id to its hold entry, `href` turns a call id into its link, or nil
  for no links, and `selected` is the call open in the drawer.
  """
  attr :run, :map, required: true
  attr :thread, :map, default: nil
  attr :facts, :map, default: %{}
  attr :holds, :map, default: %{}
  attr :href, :any, default: nil
  attr :selected, :string, default: nil
  attr :reader, :boolean, default: false

  def activity(assigns) do
    run = assigns.run
    calls = Enum.reject(run.calls, &Map.get(&1, :plumbing?, false))
    folded = Enum.reject(calls, &Map.get(&1, :owner?, false))
    owners = Enum.filter(calls, &Map.get(&1, :owner?, false))
    pinned = run.done? && run.pinned && Enum.find(folded, &(&1.call_id == run.pinned))
    open? = run.open? and not run.done?

    shape =
      cond do
        folded == [] -> :none
        open? -> :live
        match?([_], folded) -> :one
        true -> :run
      end

    assigns =
      assign(assigns,
        folded: folded,
        owners: owners,
        pinned: if(shape == :one, do: nil, else: pinned),
        shape: shape,
        refs: Entries.run_refs(run),
        live: if(open?, do: Activity.live_text(folded)),
        since: run_since(folded)
      )

    ~H"""
    <div :if={@shape != :none or @owners != []} class="grid min-w-0 grid-cols-1">
      <%= case @shape do %>
        <% :none -> %>
        <% :one -> %>
          <div id={@run.id <> "-line"} class="min-w-0">
            <.call_line
              call={hd(@folded)}
              href={@href}
              selected={@selected}
              run_line
            />
          </div>
        <% _line -> %>
          <details
            id={@run.id}
            data-run={if @shape == :live, do: "live", else: "done"}
            phx-mounted={JS.ignore_attributes(["open"])}
            class="group/run min-w-0"
          >
            <summary
              id={@run.id <> "-line"}
              class="o-line flex min-w-0 cursor-pointer list-none items-start gap-2 rounded-md px-1 py-line text-meta text-ink-2 transition-colors duration-(--o-dur-fast) hover:bg-hover desk:py-line-desk [&::-webkit-details-marker]:hidden"
            >
              <span class="o-glyph grid size-4 shrink-0 place-items-center">
                <span :if={@shape == :run} class="size-1.5 rounded-round bg-icon"></span>
                <span
                  :if={@shape == :live}
                  class="o-live-dot size-2 rounded-round bg-live shadow-glow-live"
                >
                </span>
              </span>
              <%= if @shape == :live do %>
                <span class="min-w-0 flex-1 truncate">
                  {@live.text}<span
                    :if={@live.call && @live.call[:target]}
                    class="text-graphite max-desk:hidden"
                  > {target_words(@live.call)}</span>
                </span>
                <span class="o-meta shrink-0 text-caption whitespace-nowrap text-graphite tabular-nums">
                  {live_count(@live)}<.clock
                    :if={@since}
                    id={@run.id <> "-clock"}
                    since={@since}
                    class="font-semibold text-live-ink"
                  />
                </span>
              <% else %>
                <span class="o-run-text min-w-0 flex-1 desk:truncate">
                  {Activity.run_text(@folded)}
                </span>
                <span class="o-meta shrink-0 text-caption whitespace-nowrap text-graphite tabular-nums">
                  <.run_meta calls={@folded} />
                </span>
              <% end %>
              <.icon
                name="hero-chevron-right-micro"
                class="o-chev size-3.5 shrink-0 text-icon transition-transform duration-(--o-dur-quick) group-open/run:rotate-90"
              />
            </summary>
            <div class="mb-1 ml-3 min-w-0 border-l border-line pl-2">
              <.activity_fold id={@run.id <> "-calls"} calls={@folded}>
                <.call_line
                  :for={call <- @folded}
                  call={call}
                  href={@href}
                  selected={@selected}
                  fold
                />
              </.activity_fold>
            </div>
          </details>
      <% end %>
      <div
        :if={@refs != []}
        id={@run.id <> "-facts"}
        class="mb-2 flex min-w-0 flex-wrap gap-3 pt-1 pl-7"
      >
        <FactComponents.chip
          :for={ref <- if(length(@refs) > 5, do: Enum.take(@refs, 4), else: @refs)}
          ref={ref}
          id={@run.id <> "-fact-" <> ref}
          fact={@facts[ref] && @facts[ref].fact}
          href={@facts[ref] && @facts[ref].href}
          patch={@facts[ref] && @facts[ref][:patch] == true}
          label={fact_label(@facts[ref])}
          now={replacement_value(@facts[ref])}
          glyph={fact_glyph(@facts[ref])}
        />
        <%!-- The rest wait in place, hidden, until Show reveals them. --%>
        <span :if={length(@refs) > 5} id={@run.id <> "-facts-rest"} class="contents" hidden>
          <FactComponents.chip
            :for={ref <- Enum.drop(@refs, 4)}
            ref={ref}
            id={@run.id <> "-fact-" <> ref}
            fact={@facts[ref] && @facts[ref].fact}
            href={@facts[ref] && @facts[ref].href}
            patch={@facts[ref] && @facts[ref][:patch] == true}
            label={fact_label(@facts[ref])}
            now={replacement_value(@facts[ref])}
            glyph={fact_glyph(@facts[ref])}
          />
        </span>
        <.button
          :if={length(@refs) > 5}
          id={@run.id <> "-facts-more"}
          type="button"
          size="xs"
          phx-click={
            JS.remove_attribute("hidden", to: "#" <> @run.id <> "-facts-rest")
            |> JS.hide()
          }
        >
          Show {length(@refs) - 4} more facts
        </.button>
      </div>
      <%= for call <- @owners do %>
        <.call_line call={call} href={@href} selected={@selected} owner hold={@holds[call.call_id]} />
        <div :if={@holds[call.call_id] && !@reader} class="pt-1 pb-2">
          <OnticWeb.ObjectComponents.object entry={@holds[call.call_id]} thread={@thread} />
        </div>
        <p
          :if={@reader && @holds[call.call_id]}
          class="mb-2 ml-7 border-l-2 border-line-strong pl-3 text-meta text-ink-2"
        >
          {OnticWeb.ObjectComponents.receipt_text(@holds[call.call_id].hold)}
        </p>
      <% end %>
      <.call_line :if={@pinned} call={@pinned} href={@href} selected={@selected} pinned />
    </div>
    """
  end

  # Routine calls by tool name only (ontic.web.shell.req.activity_mode):
  # reads, searches and listings. Anything else, an unknown tool or a
  # Codex shell call included, stays in view.
  @routine ~w(
    Read Glob Grep LS NotebookRead TodoRead TodoWrite
    ontology.get ontology.search ontology.facts ontology.neighbors ontology.explain
    bw.list bw.show bw.history
    status.agents status.project status.sessions status.since status.usage status.waiting status.workers
    archive.search archive.read_chunk conversations.read watches.list pr.status look.tokens
  )

  @doc """
  Whether a call is routine: a read, search or listing by its tool's name,
  that neither failed nor owns a hold. Quiet and Zen fold these.
  """
  @spec routine?(map()) :: boolean()
  def routine?(call) do
    Map.get(call, :tool) in @routine and Map.get(call, :status) != :failed and
      not Map.get(call, :owner?, false)
  end

  # A routine call hides under Quiet and Zen while its list is folded.
  defp routine_fold,
    do: [
      "[[data-activity=quiet]_[data-fold=closed]_&]:hidden",
      "[[data-activity=zen]_[data-fold=closed]_&]:hidden"
    ]

  @doc """
  A list of calls whose routine ones (`routine?/1`) fold under the Quiet
  and Zen activity modes (ontic.web.shell.req.activity_mode). html's
  data-activity, from the activity cookie, decides what shows, so the
  mode costs no assign. Under Quiet or Zen, with any routine call in the
  list, a one-tap toggle under it reads "Show 3 routine calls" and opens
  the fold in place; its hook keeps the fold open across patches. Under
  All the toggle never shows and nothing folds.
  """
  attr :id, :string, required: true
  attr :calls, :list, required: true
  slot :inner_block, required: true

  def activity_fold(assigns) do
    assigns = assign(assigns, :routine, Enum.count(assigns.calls, &routine?/1))

    ~H"""
    <div id={@id} data-fold="closed" phx-hook=".ActivityFold" class="grid min-w-0 grid-cols-1">
      {render_slot(@inner_block)}
      <div
        :if={@routine > 0}
        class="hidden [[data-activity=quiet]_&]:block [[data-activity=zen]_&]:block"
      >
        <.button
          id={@id <> "-fold"}
          type="button"
          intent={:tertiary}
          size="xs"
          data-fold-toggle
          aria-controls={@id}
          aria-expanded="false"
        >
          <span class="[[data-fold=open]_&]:hidden">
            Show {@routine} routine {plural("call", @routine)}
          </span>
          <span class="hidden [[data-fold=open]_&]:inline">Hide routine calls</span>
        </.button>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".ActivityFold">
      // Opens and closes a turn's folded routine calls in one tap, and
      // keeps the list open across the patches a live turn sends.
      export default {
        mounted() {
          this.open = false
          this.el.addEventListener("click", event => {
            if (!event.target.closest("[data-fold-toggle]")) return
            this.open = !this.open
            this.apply()
          })
        },
        updated() { this.apply() },
        apply() {
          this.el.dataset.fold = this.open ? "open" : "closed"
          this.el.querySelector("[data-fold-toggle]")?.setAttribute("aria-expanded", String(this.open))
        },
      }
    </script>
    """
  end

  @doc """
  A run's calls as `{call, calls it ran}`: each Code Mode script with the
  calls that name it by `script_id`, in order under it, and every other
  call with none. A call whose script is not in the list stands alone.
  """
  @spec script_groups([map()]) :: [{map(), [map()]}]
  def script_groups(calls) do
    scripts = for %{script?: true, call_id: id} <- calls, into: MapSet.new(), do: id
    {inner, top} = Enum.split_with(calls, &MapSet.member?(scripts, &1[:script_id]))
    by_script = Enum.group_by(inner, & &1.script_id)

    for call <- top, do: {call, Map.get(by_script, call.call_id, [])}
  end

  attr :calls, :list, required: true
  attr :lead, :string, default: nil, doc: "what stands before it, when it says something"

  # A script that failed with the call it ran counts once, as that call,
  # the way the run's line and its Evidence row count it.
  defp run_meta(assigns) do
    calls = assigns.calls
    named = Activity.named(calls)

    assigns =
      assign(assigns,
        failed: Enum.count(named, &(&1.status == :failed)),
        rest:
          [{count_status(named, :denied), "denied"}, {count_status(named, :stopped), "stopped"}]
          |> Enum.filter(fn {n, _word} -> n > 0 end)
          |> Enum.map(fn {n, word} -> "#{n} #{word}" end)
          |> Enum.concat(List.wrap(run_duration(calls)))
          |> Enum.join(" · ")
      )

    ~H"""
    <span :if={@failed > 0 or @rest != ""}>{@lead}</span><b
      :if={@failed > 0}
      class="font-semibold text-stuck-ink"
    >{@failed} failed</b><span :if={@failed > 0 and @rest != ""}> · </span>{@rest}
    """
  end

  defp count_status(calls, status), do: Enum.count(calls, &(&1.status == status))

  @doc ~s(A run's time: from its first call's start to its last call's end, or nil when an end is unknown.)
  @spec run_duration([map()]) :: String.t() | nil
  def run_duration(calls) do
    starts = calls |> Enum.map(&Map.get(&1, :started_at)) |> Enum.reject(&is_nil/1)
    ends = Enum.map(calls, &Map.get(&1, :ended_at))

    if starts != [] and ends != [] and Enum.all?(ends, &match?(%DateTime{}, &1)) do
      from = Enum.min(starts, DateTime)
      to = Enum.max(ends, DateTime)
      Activity.duration(DateTime.diff(to, from, :millisecond))
    end
  end

  defp run_since([]), do: nil

  defp run_since(calls) do
    case calls |> Enum.map(&Map.get(&1, :started_at)) |> Enum.reject(&is_nil/1) do
      [] -> nil
      starts -> Enum.min(starts, DateTime)
    end
  end

  defp live_count(%{running: n}) when n > 1, do: "#{n} running · "
  defp live_count(%{done: n}) when n > 0, do: "#{n} done · "
  defp live_count(_live), do: ""

  defp target_words(%{target: target} = call) when is_binary(target),
    do: Enum.join(Enum.reject([call[:prep], target], &is_nil/1), " ")

  defp target_words(_call), do: ""

  @doc false
  # A linked machine sends the words of its fact.
  def fact_label(%{fact: %{state: _}, text: text}), do: text

  def fact_label(%{fact: %{subject: %{name: subject}} = fact}) when is_binary(subject),
    do: "#{subject}: #{fact_value(fact)}"

  def fact_label(%{fact: fact}) when is_map(fact), do: fact_value(fact)
  def fact_label(_fact), do: nil

  defp replacement_value(%{replacement: value}), do: value
  defp replacement_value(_), do: nil

  @doc "What a fact says, without what it is about."
  @spec fact_value(map()) :: String.t()
  def fact_value(%{value_text: text}) when is_binary(text) and text != "", do: text

  def fact_value(%{object_node: %{name: name}}) when is_binary(name), do: name
  def fact_value(%{value: value}) when is_binary(value), do: value
  def fact_value(%{ref: ref}), do: ref

  @doc false
  def fact_glyph(%{fact: %{subject: %{kind_key: key}}}) when is_binary(key) do
    Enum.find(OnticWeb.Glyphs.kinds(), :note, &(Atom.to_string(&1) == key))
  end

  def fact_glyph(_fact), do: :source

  @doc """
  One call's line: inside an opened run, as an owner line above its ask or
  hold object, or pinned under its run when it failed and ended the turn.
  On the phone the verb sits over the target, each one line; on the desk
  it reads "{verb} {prep} {target}" with a shell call's command head in
  mono, then "hint · duration". A link that patches ?call= opens the
  detail; the call whose detail is open (`selected`) carries aria-current
  and the 2 px leading ink bar (`current_bar(:row)`), never a hover's
  fill (ontic.web.shell.req.current_state).
  """
  attr :call, :map, required: true
  attr :href, :any, default: nil
  attr :selected, :string, default: nil
  attr :owner, :boolean, default: false
  attr :pinned, :boolean, default: false
  attr :run_line, :boolean, default: false
  attr :hold, :map, default: nil

  attr :there, :map,
    default: nil,
    doc: "the linked thread a message stands in: `instance`, `slug`, and `reads?` for its calls"

  attr :fold, :boolean,
    default: false,
    doc: "a routine call folds under Quiet and Zen while its list is closed (`activity_fold/1`)"

  # A message to an agent on another machine names the machine and, until
  # it arrives, where it stands as a lamp: quiet while it waits on that
  # machine or after the owner denied it, turn while it waits on them, stuck
  # with Diagnose when it broke. It opens the recipient's session there
  # once that machine said which session took it.
  def call_line(%{call: %{recipient_id: recipient_id} = call} = assigns) do
    instance = call[:recipient_instance]

    path =
      cond do
        !recipient_id -> nil
        # A linked machine's agent wrote it, and its page says where it opens.
        is_map_key(call, :recipient_path) -> call.recipient_path
        instance -> remote_session_path(instance, recipient_id)
        true -> ~p"/sessions/#{recipient_id}"
      end

    id = if assigns.href, do: "evidence-sent-" <> call.call_id, else: "sent-" <> call.call_id
    assigns = assign(assigns, id: id, path: path, instance: instance)

    ~H"""
    <div
      id={@id}
      data-instance={@instance}
      data-outbox={@call[:recipient_state] && @call.recipient_state.kind}
      class="min-w-0 break-words"
    >
      <.live_component
        module={OnticWeb.SentMessage}
        id={@id <> "-message"}
        call={@call}
        path={@path}
        there={@there}
      >
        <%= if @instance || @call[:recipient_state] do %>
          <.remote_sent call={@call} instance={@instance} />
        <% else %>
          <.icon name={@call.icon} class="size-4 shrink-0 text-icon" />
          <span class="min-w-0 flex-1 truncate">
            {@call.verb}
            <span class="inline-flex align-middle">
              <.agent_mark mark={@call.recipient_mark} size={20} />
            </span>
            {@call.target}
          </span>
        <% end %>
      </.live_component>
      <.diagnose
        :if={
          @call[:recipient_state] && @call.recipient_state.kind == :failed &&
            !is_map_key(@call, :recipient_path)
        }
        id={@id <> "-diagnose"}
        failure={remote_failure(@call, @instance)}
      />
    </div>
    """
  end

  def call_line(assigns) do
    call = assigns.call
    said? = (assigns.owner or assigns.pinned or call.status == :failed) and call[:said] != nil

    said? =
      said? and
        (call.status in [:waiting, :held, :failed, :denied] or
           (assigns.hold != nil and assigns.hold.hold.status == :pending))

    # A described shell call shows its command head beside the verb, in
    # place of the target. A Codex read or search says nothing, so its
    # path or query stays.
    head = if(call[:shell?] and call[:said], do: call[:head])

    assigns =
      assign(assigns,
        id: (assigns.pinned && "pinned-" <> call.call_id) || "call-" <> call.call_id,
        verb:
          cond do
            said? and Activity.ran?(call) -> call.said
            true -> Activity.verb(call)
          end,
        target: if(said? or head != nil, do: nil, else: call[:target]),
        head: head,
        error: call.status == :failed && (call[:error] || "No error message."),
        link: assigns.href && assigns.href.(call.call_id)
      )

    assigns = assign(assigns, :routine, assigns.fold and routine?(call))

    ~H"""
    <.link
      id={@id}
      patch={@link}
      data-status={@call.status}
      data-activity-row
      data-routine={@routine}
      aria-current={@selected == @call.call_id && "true"}
      class={[
        "o-line o-call flex min-w-0 items-start gap-2 rounded-md px-1 text-meta text-ink-2 transition-colors duration-(--o-dur-fast) hover:bg-hover",
        @routine && routine_fold(),
        current_bar(:row),
        if(@run_line, do: "py-line desk:py-line-desk", else: "o-call-row"),
        @call.status == :failed && "o-bad"
      ]}
    >
      <span class="o-glyph grid size-4 shrink-0 place-items-center">
        <.call_glyph call={@call} run_line={@run_line} />
      </span>
      <span class="o-stack grid min-w-0 flex-1">
        <span class="o-v min-w-0 truncate">
          {@verb}<code
            :if={@head}
            class="o-hd ml-1.5 font-mono text-code text-graphite max-desk:hidden"
          >{@head}</code>
        </span>
        <span :if={@target} class="o-tg min-w-0 truncate text-graphite">
          <span :if={@call[:prep]} class="max-desk:hidden">{@call.prep <> " "}</span><code
            :if={@call[:mono?]}
            class="font-mono text-code"
          >{@target}</code><span :if={!@call[:mono?]}>{@target}</span>
        </span>
        <span :if={@error} id={@id <> "-error"} class="o-er line-clamp-2 text-graphite">
          {@error}
        </span>
      </span>
      <span class="o-meta shrink-0 text-caption whitespace-nowrap text-graphite tabular-nums">
        <.call_meta call={@call} hold={@hold} />
      </span>
      <.icon name="hero-chevron-right-micro" class="o-chev size-3.5 shrink-0 text-icon" />
    </.link>
    """
  end

  attr :call, :map, required: true
  attr :run_line, :boolean, default: false

  defp call_glyph(%{call: %{status: :running}} = assigns) do
    ~H"""
    <span class="o-live-dot size-2 rounded-round bg-live shadow-glow-live"></span>
    """
  end

  defp call_glyph(%{call: %{status: :failed}} = assigns) do
    ~H"""
    <.icon name="hero-x-mark-micro" class="size-3.5 text-stuck" />
    """
  end

  defp call_glyph(%{call: %{status: :denied}} = assigns) do
    ~H"""
    <.icon name="hero-no-symbol-micro" class="size-3.5 text-icon" />
    """
  end

  defp call_glyph(%{call: %{status: :stopped}} = assigns) do
    ~H"""
    <.icon name="hero-stop-micro" class="size-3.5 text-icon" />
    """
  end

  defp call_glyph(%{call: %{status: status}} = assigns) when status in [:waiting, :held] do
    ~H"""
    <.icon name="hero-pause-micro" class="size-3.5 text-icon" />
    """
  end

  defp call_glyph(%{run_line: true} = assigns) do
    ~H"""
    <span class="size-1.5 rounded-round bg-icon"></span>
    """
  end

  defp call_glyph(assigns) do
    ~H"""
    <.icon name={@call[:icon] || "hero-wrench-micro"} class="size-3.5 text-icon" />
    """
  end

  attr :call, :map, required: true
  attr :hold, :map, default: nil

  defp call_meta(%{hold: %{hold: %{status: status} = hold}} = assigns) when status != :pending do
    assigns = assign(assigns, word: settled(hold, assigns.call))

    ~H"""
    {@word}
    """
  end

  defp call_meta(%{call: %{status: :running}} = assigns) do
    ~H"""
    <.clock
      :if={@call[:started_at]}
      id={"call-" <> @call.call_id <> "-clock"}
      since={@call.started_at}
      class="font-semibold text-live-ink"
    />
    """
  end

  defp call_meta(%{call: %{status: :waiting}} = assigns) do
    ~H"""
    <b class="font-semibold text-ink-2">{Presence.word(:waiting)}</b>
    """
  end

  defp call_meta(%{call: %{status: :held}} = assigns) do
    ~H"""
    <b class="font-semibold text-ink-2">{(Activity.ran?(@call) && @call[:hint]) || "Held"}</b>
    """
  end

  defp call_meta(%{call: %{status: :failed}} = assigns) do
    ~H"""
    <b class="font-semibold text-stuck-ink">Failed</b>
    """
  end

  defp call_meta(%{call: %{status: :denied}} = assigns) do
    ~H"""
    Denied
    """
  end

  defp call_meta(%{call: %{status: :stopped}} = assigns) do
    ~H"""
    Stopped
    """
  end

  defp call_meta(assigns) do
    assigns = assign(assigns, took: call_duration(assigns.call))

    ~H"""
    {@call[:hint]}<span :if={@took} class="max-desk:hidden">{if @call[:hint], do: " · "}{@took}</span>
    <span
      :if={!@call[:hint] && @took}
      class="desk:hidden"
    >
      {@took}
    </span>
    """
  end

  # A settled hold's word on its owner line.
  defp settled(%{status: :sent}, _call), do: "Sent"
  defp settled(%{status: :denied}, _call), do: "Denied"

  defp settled(%{status: :withdrawn} = hold, _call),
    do: if(Ontic.Holds.Hold.by_ontic?(hold), do: "Settled by Ontic", else: "Withdrawn")

  defp settled(%{status: :failed}, _call), do: "Failed"
  defp settled(%{kind: :decision_ask}, _call), do: "Answered"
  defp settled(_hold, call), do: call_duration(call) || "Allowed"

  @doc """
  A finished call's time in the clock's format, or nil without both times.
  A call a Code Mode script ran has none: Claude stamps it with the
  script's end.
  """
  @spec call_duration(map()) :: String.t() | nil
  def call_duration(%{script_id: id}) when is_binary(id), do: nil

  def call_duration(%{started_at: %DateTime{} = from, ended_at: %DateTime{} = to}),
    do: Activity.duration(DateTime.diff(to, from, :millisecond))

  def call_duration(_call), do: nil

  # What a linked machine on an older Ontic does not send.
  defp missing(remote, work, helpers) do
    takes = remote.thread[:takes] || []

    [
      !work && "subagent transcripts",
      "councils" not in takes && "council rooms",
      !helpers && "helpers",
      "turn_diff" not in takes && "the turn's diff",
      "names" not in takes && "names as links",
      "sources" not in takes && "lines of cited files"
    ]
    |> Enum.filter(& &1)
  end

  defp elsewhere(%{instance: instance}, missing),
    do: "To see #{and_list(missing)} here, #{instance} needs a newer Ontic. Update it there."

  @doc """
  While a helper runs, a row under its parent's thread, below the work row while a turn runs:
  what the thread waits on, opening the helper's thread, and how long it has run. `linked` opens
  it on the machine that runs it.
  """
  attr :helper, :map, required: true
  attr :linked, :boolean, default: false

  def helper_wait(assigns) do
    ~H"""
    <.link
      id={"waiting-" <> @helper.id}
      patch={if !@linked, do: @helper.path}
      navigate={if @linked, do: @helper.path}
      data-helper-wait
      class="o-row o-row-link flex min-w-0 items-center gap-2 rounded-md text-body-sm text-graphite transition-colors duration-(--o-dur-fast) hover:bg-hover hover:text-ink offline:hidden"
    >
      <span class="o-row-glyph grid size-4 shrink-0 place-items-center" aria-hidden="true">
        <span class="o-live-dot size-2 rounded-round bg-live shadow-glow-live"></span>
      </span>
      <span class="min-w-0 truncate">
        Waiting on <span class="font-semibold text-ink">{@helper.label}</span>
      </span>
      <.harness_mark :if={@helper.harness} harness={@helper.harness} />
      <.clock
        :if={@helper.since}
        id={"waiting-" <> @helper.id <> "-clock"}
        since={@helper.since}
        class="shrink-0 text-caption font-semibold text-live-ink"
      />
      <.icon name="hero-chevron-right-micro" class="ml-auto size-3.5 shrink-0 text-icon" />
    </.link>
    """
  end

  @doc """
  What waits and what failed in the Ledger of a thread, as one button in its header that opens
  it, here and on the page of a linked machine's thread. None when nothing does.
  """
  attr :waiting, :integer, required: true
  attr :failed, :integer, required: true
  attr :tight, :boolean, default: false, doc: "a header that also names the machine"
  attr :class, :any, default: nil

  def ledger_attention(assigns) do
    ~H"""
    <.button
      :if={@waiting + @failed > 0}
      id="ledger-attention"
      intent={:tertiary}
      size="sm"
      aria-label={"Ledger, #{@waiting} waiting, #{@failed} failed"}
      title={"Ledger, #{@waiting} waiting, #{@failed} failed"}
      phx-click={JS.push("inspect_tab", value: %{tab: "ledger"}, loading: "#panel-opening")}
      class={["relative desk:@max-lg:-mx-1", @class]}
    >
      <.icon
        name={
          if @failed > 0,
            do: "hero-exclamation-triangle",
            else: "hero-clipboard-document-check"
        }
        class="size-5 shrink-0"
      />
      <%!-- Where room is short it stands on the glyph's corner, as the workbench's does. --%>
      <span class={[
        "inline-flex",
        @tight &&
          "max-desk:absolute max-desk:top-0.5 max-desk:right-0 desk:@max-2xl:absolute desk:@max-2xl:top-0.5 desk:@max-2xl:right-0"
      ]}>
        <ShellComponents.badge>{@waiting + @failed}</ShellComponents.badge>
      </span>
    </.button>
    """
  end

  @doc """
  The helpers that a thread of the linked machine `instance` waits on, from
  `OnticWeb.ThreadLive.RemoteActivity.asked/1`. Each opens its own thread there.
  """
  attr :instance, :string, required: true
  attr :helpers, :list, required: true
  attr :stop_all, :boolean, default: false, doc: "whether that machine stops them all at once"

  def linked_helpers(assigns) do
    ~H"""
    <section :if={@helpers != []} id="linked-helpers" class="grid min-w-0 grid-cols-1 gap-1">
      <h3 class="flex items-center gap-2 text-meta font-semibold text-graphite">
        Running helpers
        <OnticWeb.ShellComponents.badge tone={:quiet}>
          {length(@helpers)}
        </OnticWeb.ShellComponents.badge>
        <.button
          :if={@stop_all && match?([_, _ | _], @helpers)}
          id="linked-helpers-stop"
          type="button"
          size="xs"
          intent={:tertiary}
          phx-click="stop_helpers"
          class="ml-auto"
        >
          Stop all
        </.button>
      </h3>
      <div class="grid min-w-0 grid-cols-1 divide-y divide-line">
        <div :for={helper <- @helpers} class="flex min-w-0 items-center gap-1 max-desk:gap-2">
          <.link
            id={"linked-helper-" <> helper.id}
            navigate={Fleet.thread_path(@instance, helper.id)}
            class="flex min-h-(--o-hit) min-w-0 flex-1 items-center gap-2 rounded-md px-1 py-2 text-meta hover:bg-hover"
          >
            <span class="grid min-w-0 flex-1 grid-cols-1">
              <span class="truncate font-medium text-ink">{helper.title || helper.label}</span>
              <span class="truncate text-caption text-graphite">
                {helper.title && "#{helper.label} · "}{helper.council &&
                  "Council: #{helper.council} · "}
                <span class="font-semibold text-live-ink">
                  {Presence.word(:working)}
                  <.clock
                    :if={helper.since}
                    id={"linked-helper-clock-" <> helper.id}
                    since={helper.since}
                  />
                </span>
              </span>
            </span>
            <.harness_mark :if={helper.harness} harness={helper.harness} />
            <.icon name="hero-chevron-right-micro" class="size-3.5 shrink-0 text-icon" />
          </.link>
          <.icon_button
            id={"linked-helper-stop-" <> helper.id}
            icon="hero-stop-micro"
            label={"Stop " <> (helper.title || helper.label)}
            title="Stop"
            size="sm"
            phx-click="stop_linked_helper"
            phx-value-id={helper.id}
          />
        </div>
      </div>
    </section>
    """
  end

  @doc """
  A running clock from `since` or live countdown to `until`. `long` counts hours too,
  "1:12:04", and has its words from the server, for something that runs all night.
  """
  attr :id, :string, required: true
  attr :since, :any, default: nil
  attr :until, :any, default: nil
  attr :long, :boolean, default: false
  attr :class, :any, default: nil
  attr :targets, :list, default: []
  attr :clock_event, :string, default: nil

  def clock(%{until: %DateTime{}} = assigns) do
    ~H"""
    <time
      id={@id}
      phx-hook=".Clock"
      data-until={DateTime.to_iso8601(@until)}
      datetime={DateTime.to_iso8601(@until)}
      phx-update="ignore"
      class={["tabular-nums offline:hidden", @class]}
    >
      {OnticWeb.ThreadGuard.countdown_words(@until)}
    </time>
    """
  end

  def clock(%{since: nil} = assigns) do
    ~H"""
    <span
      :if={@targets != []}
      hidden
      id={@id}
      phx-hook=".Clock"
      phx-update="ignore"
      data-clock-targets={Jason.encode!(@targets)}
      data-clock-event={@clock_event}
    />
    """
  end

  def clock(assigns) do
    ~H"""
    <time
      id={@id}
      phx-hook=".Clock"
      data-since={DateTime.to_iso8601(@since)}
      data-format={@long && "long"}
      phx-update="ignore"
      class={["tabular-nums offline:hidden", @class]}
      phx-no-format
    >{if @long, do: long_words(@since)}</time>
    """
  end

  defp long_words(since) do
    seconds = max(DateTime.diff(DateTime.utc_now(), since), 0)
    minute = "#{rem(div(seconds, 60), 60)}"
    second = String.pad_leading("#{rem(seconds, 60)}", 2, "0")

    case div(seconds, 3600) do
      0 -> "#{minute}:#{second}"
      hours -> "#{hours}:#{String.pad_leading(minute, 2, "0")}:#{second}"
    end
  end

  ## Councils

  @doc """
  A council in its parent's thread, right where its `helpers.council` call
  ran (ontic.web.threads.req.council_card): one quiet card on raised, its
  topic and how the council stands, then one row per member in seat order
  with its harness mark, role and label. A running member counts its time
  on the client's clock behind the live dot, one held on the owner shows the
  turn lamp, an answered one a check, and one that ended without an answer
  says why with Diagnose. It holds no prose and parses no Markdown; a row,
  with a chevron at its end, opens the member's answer in the council
  drawer (`council_drawer/1`) through `href`, a function of the member's
  id, and the open member's row carries the current bar. It reports its
  markup's bytes on `[:ontic, :council, :render]`.
  """
  attr :entry, :map, required: true
  attr :href, :any, required: true

  def council(assigns) do
    members = assigns.entry.members
    assigns = assign(assigns, members: members, rollup: council_rollup(members))
    rendered = assigns |> council_card() |> Phoenix.HTML.Safe.to_iodata()

    :telemetry.execute([:ontic, :council, :render], %{bytes: IO.iodata_length(rendered)}, %{
      members: length(members)
    })

    assigns = assign(assigns, :rendered, {:safe, rendered})

    ~H"""
    {@rendered}
    """
  end

  defp council_card(%{members: []} = assigns) do
    ~H"""
    <p id={@entry.id} data-entry="council" class="text-meta text-graphite">
      This council's members are gone.
    </p>
    """
  end

  # Its layout lives in app.css's .o-council rules and its rows are written
  # tight, so four members stay well under 4 KB (req.council_budget).
  defp council_card(assigns) do
    ~H"""
    <section
      id={@entry.id}
      data-entry="council"
      class="o-council"
      style={"contain-intrinsic-size: auto #{council_height(@members)}px"}
    >
      <header>
        <h3 class="line-clamp-2">
          <.link
            patch={@href.(nil)}
            class="underline underline-offset-2 max-desk:flex max-desk:items-center max-desk:min-h-(--o-hit)"
            title="Open Council Room"
          >
            Council on {council_preview(hd(@members).topic, 120)}
          </.link>
        </h3>
        <ShellComponents.lamp kind={@rollup.kind} variant={:text}>
          {@rollup.word}
        </ShellComponents.lamp>
      </header>
      <ul phx-no-format><li :for={m <- @members}><.link
        id={"seat-" <> m.id}
        patch={@href.(m.id)}
        aria-current={@entry[:open] == m.id && "true"}
        class={["o-council-row", @entry[:open] == m.id && current_bar(:row)]}
      ><.harness_mark harness={m.harness} /><span><b>{council_preview(m.role || m.label, 96)}</b><i :if={m.role}>{council_preview(m.label, 48)}</i></span><.council_seat member={m} /><span class="hero-chevron-right-micro"></span></.link><.failure
        :if={m.failure}
        id={"seat-" <> m.id <> "-failure"}
        failure={m.failure}
        linked={m[:linked] != nil}
        class="px-3 pb-2"
      >{m.why}</.failure><p
        :if={m.why && !m.failure}
        id={"seat-" <> m.id <> "-why"}
        class="px-3 pb-2 text-meta text-graphite"
      >{m.why}</p></li></ul>
    </section>
    """
  end

  # Budget the escaped bytes, since even a short run of quotes can fill the card.
  defp council_preview(nil, _limit), do: nil

  defp council_preview(text, limit) do
    prefix = String.byte_slice(text, 0, limit)
    {:safe, escaped} = Phoenix.HTML.html_escape(prefix)

    cond do
      IO.iodata_length(escaped) > limit -> String.byte_slice(prefix, 0, div(limit, 6)) <> "…"
      prefix != text -> prefix <> "…"
      true -> text
    end
  end

  attr :member, :map, required: true

  # How one seat stands: the turn lamp while it waits on the owner, the live
  # dot and its running time while it works, a check once it answered, and
  # nothing here for one that ended, whose reason reads under the row: as
  # a failure with Diagnose, or a quiet line when the owner ended it.
  defp council_seat(%{member: %{outcome: :running, presence: :waiting}} = assigns) do
    ~H"""
    <ShellComponents.lamp kind="turn" variant={:text}>{Presence.word(:waiting)}</ShellComponents.lamp>
    """
  end

  defp council_seat(%{member: %{outcome: :running}} = assigns) do
    ~H"""
    <ShellComponents.lamp kind="live" variant={:text}>
      <.clock
        id={"seat-" <> @member.id <> "-clock"}
        since={@member.since}
      />
    </ShellComponents.lamp>
    """
  end

  defp council_seat(%{member: %{outcome: :answered}} = assigns) do
    ~H"""
    <span class="hero-check-micro" role="img" aria-label="Answered"></span>
    """
  end

  defp council_seat(assigns), do: ~H""

  # How the council stands, in one lamp: while a member runs, the most
  # urgent running member's presence word; once all have settled, how
  # many answered.
  defp council_rollup(members) do
    case Enum.filter(members, &(&1.outcome == :running)) do
      [] ->
        answered = Enum.count(members, &(&1.outcome == :answered))

        %{
          kind: if(answered > 0, do: "done", else: "quiet"),
          word: "#{answered} of #{length(members)} answered"
        }

      running ->
        presence = Enum.min_by(Enum.map(running, & &1.presence), &council_urgency/1)
        %{kind: presence_kind(presence), word: Presence.word(presence)}
    end
  end

  defp council_urgency(presence),
    do: Enum.find_index([:waiting, :stuck, :working, :idle, :off], &(&1 == presence))

  defp presence_kind(:waiting), do: "turn"
  defp presence_kind(:working), do: "live"
  defp presence_kind(:stuck), do: "stuck"
  defp presence_kind(_presence), do: "quiet"

  # The card's height before it draws, for content-visibility: the header
  # and a row per member, a failed one with its reason under it.
  defp council_height(members),
    do: 46 + Enum.reduce(members, 8, &(&2 + if(&1.failure, do: 92, else: 44)))

  @doc """
  One council member's answer in the drawer over the page
  (ontic.web.threads.req.council_reader), on `Surfaces.sheet/1` with
  `desk={:drawer}`: the council's topic, a `<.segmented>` switch between
  its members and where the open one runs, then its answer, read from its
  harness's storage only when it opens and drawn from the parts the page
  keeps for it. Open thread patches to the member's own thread and Copy
  copies the answer as written. `answer` is nil while the member works,
  `:loading`, `:none`, `{:failed, failure}` or `%{text:, parts:}`.
  """
  attr :council, :map, required: true
  attr :answer, :any, default: nil
  attr :facts, :map, default: %{}
  attr :tickets, :map, default: %{}
  attr :links, :map, default: nil
  attr :close, :string, required: true

  def council_drawer(assigns) do
    assigns = assign(assigns, :member, assigns.council.member)

    ~H"""
    <.sheet
      id="council-drawer"
      close={JS.patch(@close)}
      desk={:drawer}
      detents={[:medium, :large]}
      key={@member.id}
      pad={false}
      role="dialog"
      aria-labelledby="council-drawer-title"
    >
      <header class="grid shrink-0 grid-cols-1 gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
        <div class="flex items-start gap-2">
          <.icon name="hero-user-group-micro" class="mt-1 size-4 shrink-0 text-icon" />
          <h2
            id="council-drawer-title"
            class="line-clamp-2 min-w-0 flex-1 text-body leading-body-sm font-semibold wrap-anywhere text-ink"
          >
            Council on {@council.topic}
          </h2>
          <.icon_button
            id="council-drawer-close"
            icon="hero-x-mark"
            label="Close"
            phx-click={JS.patch(@close)}
            class="-my-2 -mr-2"
          />
        </div>
        <.segmented
          id="council-members"
          label="Member"
          value={@member.id}
          name="member"
          on_pick="council_member"
          size="sm"
          class="max-h-32 flex-wrap overflow-y-auto overscroll-contain"
          options={for m <- @council.members, do: %{value: m.id, label: m.role || m.label}}
        />
        <.runs_on
          id="council-drawer-runs"
          variant={:tags}
          harness={@member.harness}
          model={@member.model}
          effort={@member.effort}
          profile={@member.profile}
          domain={@member.domain}
        />
      </header>
      <div
        id="council-drawer-body"
        class="grid min-h-0 min-w-0 flex-1 content-start gap-3 overflow-y-auto overscroll-contain px-4 pt-3 pb-4"
      >
        <.council_answer
          member={@member}
          answer={@answer}
          facts={@facts}
          tickets={@tickets}
          links={@links}
        />
      </div>
      <footer class="flex shrink-0 flex-wrap items-center gap-2 border-t border-line px-4 pt-3 pb-safe-sheet desk:pb-3">
        <.button
          :if={@member[:opens?] != false}
          id="council-drawer-open"
          intent={:secondary}
          size="sm"
          patch={if !@member[:linked], do: Ontic.Helpers.thread_path(@member.id)}
          navigate={if @member[:linked], do: Fleet.thread_path(@member.linked, @member.id)}
        >
          Open thread
        </.button>
        <.button
          :if={is_map(@answer)}
          id="council-drawer-copy"
          intent={:tertiary}
          size="sm"
          type="button"
          data-copy={Markdown.copy_text(@answer.text)}
        >
          <.icon name="hero-document-duplicate-micro" class="size-3.5" />
          <span data-copy-label>Copy</span>
        </.button>
      </footer>
    </.sheet>
    """
  end

  def council_room(assigns) do
    assigns = assign(assigns, :rollup, council_rollup(assigns.council.members))

    ~H"""
    <.sheet
      id="council-room"
      close={JS.patch(@close)}
      desk={:drawer}
      detents={[:large]}
      key={@council.id}
      pad={false}
      role="dialog"
      aria-labelledby="room-title"
      class="desk:w-full!"
    >
      <header class="flex shrink-0 items-center gap-3 border-b border-line px-4 pb-3 desk:pt-4">
        <div class="min-w-0 flex-1">
          <h2 id="room-title" class="line-clamp-2 text-lead font-semibold wrap-anywhere text-ink">
            Council on {@council.topic}
          </h2>
          <ShellComponents.lamp kind={@rollup.kind} variant={:text}>
            {@rollup.word}
          </ShellComponents.lamp>
        </div>
        <.icon_button
          id="room-close"
          icon="hero-x-mark"
          label="Close Council Room"
          phx-click={JS.patch(@close)}
        />
      </header>
      <div
        id={"room-" <> @council.id}
        phx-hook=".CouncilRoom"
        class="flex min-h-0 flex-1 flex-col pb-safe-sheet desk:pb-0"
      >
        <.segmented
          id="room-seats"
          label="Go to member"
          value={hd(@council.members).id}
          lit_by={:aria}
          class="m-2 shrink-0 overflow-x-auto overscroll-contain [&>button]:max-w-48 [&>button]:shrink-0"
          options={
            for {m, i} <- Enum.with_index(@council.members, 1),
                do: %{
                  value: m.id,
                  label: "#{i} · #{council_preview(m.role || m.label, 96)}",
                  tooltip: m.role || m.label
                }
          }
        />
        <div
          data-panes
          phx-mounted={JS.ignore_attributes("data-focused")}
          class="flex min-h-0 flex-1 snap-x snap-mandatory overflow-x-auto overscroll-x-contain"
        >
          <.room_pane
            :for={m <- @council.members}
            :key={m.id}
            member={m}
            pane={@council.panes[m.id]}
            answer={@council.answers[m.id]}
            facts={@facts}
            tickets={@tickets}
            links={@links}
          />
        </div>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".CouncilRoom">
        export default {
          mounted() {
            const strip = this.el.querySelector("[data-panes]")
            const tabs = Array.from(this.el.querySelectorAll("#room-seats button"))
            const panes = Array.from(strip.children)
            let selected = 0
            let focused = false
            this.restore = () => {
              strip.toggleAttribute("data-focused", focused)
              panes.forEach(p => {
                const button = p.querySelector("[data-expand]")
                button.textContent = focused ? "Compare" : "Focus"
                button.setAttribute("aria-expanded", String(focused))
              })
              tabs.forEach((tab, n) => tab.setAttribute("aria-checked", String(selected === n)))
            }
            const select = i => {
              selected = i
              tabs.forEach((tab, n) => tab.setAttribute("aria-checked", String(i === n)))
              tabs[i].scrollIntoView({block:"nearest", inline:"nearest"})
            }
            const go = i => {
              select(i)
              panes[i].scrollIntoView({block:"nearest", inline:"nearest"})
            }
            tabs.forEach((tab, i) => tab.onclick = () => go(i))
            panes.forEach((pane, i) => {
              const button = pane.querySelector("[data-expand]")
              button.onclick = () => {
                focused = !focused
                this.restore()
                go(i)
              }
            })
            this.restore()
            strip.onscroll = () => {
              const width = panes[0].offsetWidth
              if (!width) return
              const left = Math.round(strip.scrollLeft / width)
              const end = left + Math.round(strip.clientWidth / width)
              if (selected < left || selected >= end) select(Math.max(0, Math.min(left, tabs.length - 1)))
            }
          },
          updated() { this.restore() }
        }
      </script>
    </.sheet>
    """
  end

  defp room_pane(assigns) do
    ~H"""
    <article
      id={"pane-" <> @member.id}
      class="flex min-w-0 shrink-0 basis-full snap-start flex-col border-r border-line last:border-0 desk:basis-1/2 panel:basis-1/3 only:basis-full"
    >
      <header class="shrink-0 border-b border-line p-3">
        <div class="flex items-center gap-2">
          <.harness_mark harness={@member.harness} />
          <h3
            class="min-w-0 flex-1 truncate text-body font-semibold text-ink"
            title={@member.role || @member.label}
          >
            {@member.role || @member.label}
          </h3>
          <.button data-expand intent={:tertiary} size="sm" class="max-desk:hidden">Focus</.button>
        </div>
        <p :if={@member.role} class="truncate text-meta text-graphite">{@member.label}</p>
        <.link
          :if={@member[:opens?] != false}
          patch={if !@member[:linked], do: Ontic.Helpers.thread_path(@member.id)}
          navigate={if @member[:linked], do: Fleet.thread_path(@member.linked, @member.id)}
          class="inline-flex min-h-(--o-hit) items-center text-meta font-semibold text-ink underline underline-offset-2"
        >
          Open thread
        </.link>
      </header>
      <div
        id={"pane-body-" <> @member.id}
        phx-hook=".CouncilFollow"
        data-live={@member.outcome == :running}
        class="min-h-0 flex-1 overflow-y-auto overscroll-y-contain p-4 wrap-anywhere"
      >
        <script :type={Phoenix.LiveView.ColocatedHook} name=".CouncilFollow">
          export default {
            mounted() {
              if (this.el.hasAttribute("data-live")) this.el.scrollTop = this.el.scrollHeight
            },
            beforeUpdate() {
              const el = this.el
              this.live = el.hasAttribute("data-live")
              this.follow = el.scrollHeight - el.scrollTop - el.clientHeight <= 1
            },
            updated() {
              if (!this.live || !this.follow) return
              this.el.scrollTop = this.el.hasAttribute("data-live") ? this.el.scrollHeight : 0
            }
          }
        </script>
        <%= cond do %>
          <% @member.outcome == :answered -> %>
            <.council_answer
              member={@member}
              answer={@answer || :loading}
              facts={@facts}
              tickets={@tickets}
              links={@links}
              suffix={"-" <> @member.id}
            />
          <% @member.failure -> %>
            <.failure
              id={"pane-failure-" <> @member.id}
              failure={@member.failure}
              linked={@member[:linked] != nil}
            >
              {@member.why}
            </.failure>
          <% @member.outcome == :ended -> %>
            <p class="text-graphite">{@member.why}</p>
          <% @member.presence in [:off, :stuck] -> %>
            <ShellComponents.lamp kind={presence_kind(@member.presence)} variant={:text}>
              {Presence.word(@member.presence)}
            </ShellComponents.lamp>
          <% @pane -> %>
            <% pane = CouncilRoom.shown(@pane) %>
            <p :if={pane.incomplete?} class="text-meta text-graphite">
              Some earlier activity is unavailable.
            </p>
            <p :if={pane.earlier > 0} class="text-meta text-graphite">
              {pane.earlier} earlier {if pane.earlier == 1, do: "step", else: "steps"}
            </p>
            <p :for={words <- pane.steps} class="text-meta text-graphite">
              {words}
            </p>
            <p :if={pane.draft} class="mt-2 whitespace-pre-wrap text-body text-ink">
              {pane.draft}
            </p>
            <% waiting = pane.waiting? or @member.presence == :waiting %>
            <ShellComponents.lamp
              :if={waiting or not pane.acting?}
              kind={if waiting, do: "turn", else: "live"}
              variant={:text}
            >
              {if waiting, do: Presence.word(:waiting), else: pane.text}
            </ShellComponents.lamp>
          <% true -> %>
            <.spinner />
        <% end %>
      </div>
    </article>
    """
  end

  attr :member, :map, required: true
  attr :answer, :any, required: true
  attr :suffix, :string, default: ""
  attr :facts, :map, required: true
  attr :tickets, :map, required: true
  attr :links, :map, default: nil

  defp council_answer(%{answer: %{parts: _}} = assigns) do
    ~H"""
    <div
      id={"council-answer-" <> @member.id}
      class="md-prose min-w-0 wrap-anywhere"
      phx-no-format
    ><.prose_parts id={"council-answer-" <> @member.id} parts={@answer.parts} facts={@facts} tickets={@tickets} links={@links} /></div>
    """
  end

  defp council_answer(%{answer: :loading} = assigns) do
    ~H"""
    <p
      id={"council-answer-loading" <> @suffix}
      role="status"
      class="flex items-center gap-2 text-graphite"
    >
      <.spinner /> Loading the answer
    </p>
    """
  end

  defp council_answer(%{answer: {:failed, failure}} = assigns) do
    assigns = assign(assigns, :failure, failure)

    ~H"""
    <.failure
      id={"council-answer-failure" <> @suffix}
      failure={@failure}
      linked={@member[:linked] != nil}
    >
      Could not read this answer.
      <:retry>
        <.button size="sm" type="button" phx-click="council_retry" phx-value-member={@member.id}>
          Retry
        </.button>
      </:retry>
    </.failure>
    """
  end

  defp council_answer(%{answer: :none} = assigns) do
    ~H"""
    <p id={"council-answer-none" <> @suffix} class="text-body-sm text-graphite">
      Its answer is not in its thread any more. Open the thread to read what it said.
    </p>
    """
  end

  defp council_answer(%{member: %{outcome: :ended}} = assigns) do
    ~H"""
    <p id="council-answer-none" class="text-body-sm text-graphite">{@member.why}</p>
    """
  end

  defp council_answer(assigns) do
    ~H"""
    <p id="council-answer-pending" class="text-body-sm text-graphite">
      {@member.role || @member.label} is still working. Its answer shows here when it finishes.
    </p>
    """
  end

  ## The call detail

  @doc """
  One call in full (ontic.web.threads.req.call_detail), in a
  `Surfaces.sheet/1`: on the phone a bottom sheet at 64 percent of the
  screen that drags to 92, on the desk a drawer over the page's right edge
  at every width, so the
  thread's centered column never moves or rewraps under the line the owner
  clicked. The header stays pinned and the body is the only scroller.
  Back, Esc, the X, a drag down and a scrim tap close it through `close`.

  `detail` is `%{id, state, words, raw, reader}`: `state` is :loading,
  :running, :done, :gone or :error (then `error` says why); `words` the call's `Ontic.Activity` words and
  status; `raw` its name, input, output, times and status from the
  session's call cache or the harness's storage; `reader` the link to the
  session reader's turn. Asked shows the input as rows, never JSON;
  Returned tests the output for JSON first and digests it, with the raw
  text one tap away.
  """
  attr :detail, :map, required: true
  attr :close, :string, required: true

  def call_detail(assigns) do
    ~H"""
    <.sheet
      id="call-detail"
      close={JS.patch(@close)}
      desk={:drawer}
      detents={[:medium, :large]}
      key={@detail.id}
      pad={false}
      role="dialog"
      aria-labelledby="call-detail-title"
    >
      <.detail_parts detail={@detail} close={@close} />
    </.sheet>
    """
  end

  attr :detail, :map, required: true
  attr :close, :string, required: true

  attr :back, :string,
    default: nil,
    doc: "the evidence list's path, for a detail inside the drawer"

  # A call's detail: its head (Back to the evidence list inside the
  # drawer, what it did, when and how it ended, Close) and its body.
  defp detail_parts(assigns) do
    detail = assigns.detail
    raw = detail[:raw] || %{}
    words = detail[:words] || Activity.call(raw[:name], raw[:input])

    assigns =
      assign(assigns,
        words: words,
        raw: raw,
        title: detail_title(words, detail.state),
        caption: detail_caption(raw, words, detail.state)
      )

    ~H"""
    <div :if={@back} class="shrink-0 px-2 pt-1 desk:pt-2">
      <.button id="call-back" patch={@back} intent={:tertiary} size="xs" class="o-ghost">
        <.icon name="hero-chevron-left-micro" class="size-3.5" /> Evidence
      </.button>
    </div>
    <header class="flex shrink-0 items-start gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
      <span class="grid size-7 shrink-0 place-items-center rounded-md bg-well text-icon">
        <.icon name={@words[:icon] || "hero-wrench-micro"} class="size-4" />
      </span>
      <div class="grid min-w-0 flex-1 gap-0.5">
        <h2
          id="call-detail-title"
          class="text-body leading-body-sm font-semibold text-ink wrap-anywhere"
        >
          {@title}
        </h2>
        <p id="call-detail-caption" class="text-caption text-graphite tabular-nums">
          {@caption}
        </p>
      </div>
      <.icon_button
        patch={@close}
        id="call-close"
        icon="hero-x-mark"
        label="Close"
        class="-mt-2 -mr-2"
      />
    </header>
    <div
      id="call-detail-body"
      phx-hook=".CallOutputScroll"
      data-live={to_string(@detail.state == :running)}
      class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-2 overflow-y-auto overscroll-contain px-4 pt-3 pb-safe-sheet text-meta text-ink-2"
    >
      <script :type={Phoenix.LiveView.ColocatedHook} name=".CallOutputScroll">
        const LIVE_EDGE_PX = 4
        export default {
          mounted() {
            this.locked = true
            this.prevTop = 0
            this.onScroll = () => {
              const gap = this.el.scrollHeight - this.el.clientHeight - this.el.scrollTop
              this.locked = gap <= LIVE_EDGE_PX
              this.prevTop = this.el.scrollTop
            }
            this.el.addEventListener("scroll", this.onScroll, {passive: true})
          },
          beforeUpdate() {
            const gap = this.el.scrollHeight - this.el.clientHeight - this.el.scrollTop
            this.locked = gap <= LIVE_EDGE_PX
            this.prevTop = this.el.scrollTop
          },
          updated() {
            if (this.el.dataset.live === "true" && this.locked) {
              this.el.scrollTop = this.el.scrollHeight
            } else if (typeof this.prevTop === "number") {
              this.el.scrollTop = this.prevTop
            }
          },
          destroyed() {
            this.el.removeEventListener("scroll", this.onScroll)
          }
        }
      </script>
      <%= case @detail.state do %>
        <% :loading -> %>
          <p id="call-detail-loading" class="flex items-center gap-2 text-graphite" aria-busy="true">
            <.spinner /> Loading
          </p>
        <% :gone -> %>
          <p id="call-detail-gone" class="text-graphite">
            Ontic can't find this call in the session history.
          </p>
        <% :error -> %>
          <.call_error error={@detail.error} />
        <% _state -> %>
          <.asked id="call-detail-asked" name={@raw[:name]} input={@raw[:input]} words={@words} />
          <.bounded_returned :if={@detail[:bounded]} detail={@detail} />
          <.returned
            :if={!@detail[:bounded]}
            id="call-detail-returned"
            state={@detail.state}
            raw={@raw}
            words={@words}
          />
          <.call_error
            :if={@detail[:error]}
            error={@detail.error <> " This is what was read before."}
          />
          <.output_cut :if={!@detail[:bounded] and @raw[:truncated?]} detail={@detail} raw={@raw} />
          <div class="mt-1 flex flex-wrap gap-x-4 gap-y-1 border-t border-line pt-1">
            <button
              :if={copyable_output?(@detail, @raw)}
              id="call-detail-copy"
              type="button"
              data-copy-from="call-detail-raw"
              class="o-ghost inline-flex min-h-(--o-hit) cursor-pointer items-center gap-1.5 rounded-sm text-meta font-semibold text-ink hover:bg-hover desk:min-h-(--o-control-xs)"
            >
              <.icon name="hero-document-duplicate-micro" class="size-3.5 text-icon" />
              <span data-copy-label>
                {if @raw[:truncated?] and !@detail[:bounded],
                  do: "Copy this part",
                  else: "Copy output"}
              </span>
            </button>
            <.link
              :if={@detail[:reader]}
              navigate={@detail.reader}
              id="call-detail-reader"
              class="o-ghost inline-flex min-h-(--o-hit) items-center gap-1.5 rounded-sm text-meta font-semibold text-ink hover:bg-hover desk:min-h-(--o-control-xs)"
            >
              <.icon name="hero-arrow-top-right-on-square-micro" class="size-3.5 text-icon" />
              Open in the session reader
            </.link>
            <%!-- The harness's own name for the tool, such as an MCP id, is
                   for debugging: the title already says what it did. --%>
            <details :if={@raw[:name]} id="call-detail-raw-name" class="group/raw basis-full">
              <summary class="o-ghost inline-flex min-h-(--o-hit) cursor-pointer list-none items-center gap-1.5 rounded-sm text-meta font-semibold text-ink desk:min-h-(--o-control-xs) [&::-webkit-details-marker]:hidden">
                <.icon name="hero-code-bracket-micro" class="size-3.5 text-icon" />
                <span class="group-open/raw:hidden">Show raw</span>
                <span class="hidden group-open/raw:inline">Hide raw</span>
              </summary>
              <p
                id="call-detail-name"
                class="pt-1 font-mono text-caption break-words text-graphite"
              >
                {dotted(@raw.name)}
              </p>
            </details>
          </div>
          <pre :if={!@detail[:bounded]} id="call-detail-raw" hidden>{@raw[:output]}</pre>
      <% end %>
    </div>
    """
  end

  defp call_error(assigns) do
    ~H"""
    <div id="call-detail-error" class="grid justify-items-start gap-2">
      <p role="status" class="text-graphite">{@error}</p>
      <.button id="call-detail-retry" size="sm" phx-click="read_call">Retry</.button>
    </div>
    """
  end

  # What stands here of an output that did not come whole, and the way to the rest.
  defp output_cut(assigns) do
    ~H"""
    <div id="call-detail-cut" class="grid justify-items-start gap-2">
      <p role="status" class="text-meta text-graphite">
        {if @raw[:next],
          do: "This is the first #{size(@raw.output)} of #{size_words(@raw.size)}.",
          else: "This is only a part of the output."}
        {@detail[:rest_error]}
      </p>
      <.button
        :if={@raw[:next]}
        id="call-detail-rest"
        size="sm"
        intent={:secondary}
        phx-click="read_call_rest"
        disabled={@detail[:reading_on] != nil}
      >
        {if @detail[:reading_on], do: "Loading", else: "Show more output"}
      </.button>
    </div>
    """
  end

  defp copyable_output?(detail, raw) do
    is_binary(raw[:output]) and raw.output != "" and
      (!detail[:output] or !detail.output.large? or detail[:output_loaded])
  end

  @output_limit 64 * 1024

  @doc false
  def summarize_output(raw, words) do
    output = raw[:output] || ""
    failed? = raw[:status] == :failed or words[:status] == :failed
    large? = !failed? and byte_size(output) > @output_limit
    tail? = words[:shell?] == true
    digest = if !failed?, do: Activity.json_digest(output)

    {preview, clipped_lines?} =
      if !failed? and is_nil(digest) do
        lines = output |> output_slice(tail?) |> String.trim_trailing() |> String.split("\n")

        preview =
          lines
          |> Enum.take(if(tail?, do: -12, else: 12))
          |> Enum.map_join("\n", fn line ->
            if words[:tool] in ["Read", "NotebookRead"],
              do: Regex.replace(~r/^\s*\d+→/u, line, ""),
              else: line
          end)

        {preview, length(lines) > 12}
      else
        {nil, false}
      end

    %{
      size: size(output),
      large?: large?,
      failed?: failed?,
      empty?: output == "",
      image?: output == "[image]",
      truncated?: large? or clipped_lines?,
      preview: if(large? && preview, do: bounded_html(preview), else: preview),
      digest: output_digest(digest)
    }
  end

  defp bounded_html(text) do
    escaped = text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
    preview = String.byte_slice(escaped, 0, @output_limit)

    # An escaped character is at most six bytes. Drop a partial entity at the cut.
    {:safe,
     if(byte_size(escaped) > @output_limit, do: drop_partial_entity(preview), else: preview)}
  end

  defp drop_partial_entity(text) do
    start = max(0, byte_size(text) - 5)

    case List.last(:binary.matches(text, "&", scope: {start, byte_size(text) - start})) do
      {pos, 1} ->
        if :binary.match(text, ";", scope: {pos, byte_size(text) - pos}) == :nomatch,
          do: binary_part(text, 0, pos),
          else: text

      nil ->
        text
    end
  end

  defp output_slice(text, true) when byte_size(text) > @output_limit,
    do: String.byte_slice(text, byte_size(text) - @output_limit, @output_limit)

  defp output_slice(text, _tail), do: String.byte_slice(text, 0, @output_limit)

  defp output_digest(%{items: items} = digest),
    do: %{
      count: digest.count,
      lines: Enum.map(Activity.preview(items), &String.byte_slice(&1, 0, 512))
    }

  defp output_digest(%{rows: rows}),
    do: %{
      rows:
        Enum.map(rows, fn {key, value} ->
          {String.byte_slice(key, 0, 128), String.byte_slice(value, 0, 512), false}
        end)
    }

  defp output_digest(nil), do: nil

  attr :detail, :map, required: true

  defp bounded_returned(assigns) do
    output = assigns.detail.output
    detail = assigns.detail
    json = if output.digest && !output.large? && detail.output_shown, do: detail[:pretty_json]
    assigns = assign(assigns, output: output, pretty_json: json)

    ~H"""
    <section id="call-detail-returned" class="grid min-w-0 gap-1.5">
      <p class="mt-2 text-caption font-semibold text-graphite">Output</p>
      <%= cond do %>
        <% @output.empty? -> %>
          <p class="text-graphite">
            {if(@detail.state == :running, do: "Running.", else: "No output.")}
          </p>
        <% @output.image? -> %>
          <p class="text-graphite">Image</p>
        <% !@output.failed? && (@output.digest || !@detail.output_shown) -> %>
          <%= case @output.digest do %>
            <% %{count: count, lines: lines} -> %>
              <p id="call-detail-returned-count" class="text-ink">
                {count} {if(count == 1, do: "result", else: "results")}{if(count > 3,
                  do: ". The first 3:",
                  else: ":"
                )}
              </p>
              <ul class="grid gap-1.5">
                <li
                  :for={line <- lines}
                  class="line-clamp-2 font-mono text-code text-ink-2 wrap-anywhere"
                >
                  {line}
                </li>
              </ul>
            <% %{rows: rows} -> %>
              <.rows id="call-detail-returned-rows" rows={rows} full />
            <% nil -> %>
              <pre
                id="call-detail-returned-text"
                class="font-mono text-code whitespace-pre-wrap text-ink-2 wrap-anywhere"
              >{@output.preview}</pre>
          <% end %>
        <% true -> %>
      <% end %>
      <pre
        :if={!@output.large? || @detail[:output_loaded]}
        id="call-detail-raw"
        hidden={!@output.failed? && (!@detail.output_shown || @pretty_json != nil)}
        class="font-mono text-code whitespace-pre-wrap text-ink-2 wrap-anywhere"
      >{@detail.raw[:output]}</pre>
      <pre
        :if={@pretty_json}
        id="call-detail-pretty-json"
        class="font-mono text-code whitespace-pre-wrap text-ink-2 wrap-anywhere"
      >{@pretty_json}</pre>
      <.button
        :if={
          !@output.failed? &&
            ((@output.truncated? && !@detail.output_shown) || @output.digest)
        }
        id="call-detail-show-output"
        type="button"
        intent={:secondary}
        size="sm"
        phx-click="load_call_output"
        phx-value-id={@detail.id}
        aria-expanded={to_string(@detail.output_shown)}
        class="w-fit max-w-full"
        disabled={@detail[:output_request] != nil}
      >
        {cond do
          @detail.output_shown -> "Hide raw JSON"
          @output.large? -> "Show full output (#{@output.size})"
          @output.digest -> "Show raw JSON"
          true -> "Show full output"
        end}
      </.button>
    </section>
    """
  end

  defp detail_title(words, :loading), do: Activity.words(words)

  defp detail_title(words, _state) do
    # A call that did not run has only its refusal to count.
    if words[:hint] && Activity.ran?(words),
      do: "#{Activity.words(words)}: #{words.hint}",
      else: Activity.words(words)
  end

  defp detail_caption(raw, words, state) do
    at = raw[:started_at] && Stamp.stamp(raw.started_at)
    took = call_duration(raw)

    status =
      case {state, words[:status] || raw[:status]} do
        {:loading, _} -> "Loading"
        {:error, nil} -> nil
        {:running, _} -> "Running"
        {_, :failed} -> "Failed"
        {_, :denied} -> "Denied"
        {_, :stopped} -> "Stopped"
        {_, s} when s in [:waiting, :held] -> Presence.word(:waiting)
        _ -> "Done"
      end

    Enum.join(Enum.reject([at, took, status], &is_nil/1), " · ")
  end

  attr :id, :string, required: true
  attr :name, :string, default: nil
  attr :input, :any, default: nil
  attr :words, :map, required: true

  # A Code Mode script reads as the code it ran; its calls have rows of their own.
  defp asked(%{words: %{script?: true}} = assigns) do
    assigns = assign(assigns, code: (assigns.input || %{})["code"] || "")

    ~H"""
    <section id={@id} class="grid min-w-0 gap-1.5">
      <p class="text-caption font-semibold text-graphite">Script</p>
      <pre
        id={@id <> "-script"}
        class="rounded-md bg-well px-3 py-2 font-mono text-code whitespace-pre-wrap text-ink wrap-anywhere"
      >{@code}</pre>
    </section>
    """
  end

  # The input as rows, never as JSON: a shell call's description then its
  # command, an edit its diff, anything else one row per key.
  defp asked(%{words: %{shell?: true}} = assigns) do
    input = assigns.input || %{}
    command = input["command"] || input["CommandLine"] || input["cmd"] || ""

    assigns =
      assign(assigns,
        description: input["description"],
        command: if(is_list(command), do: Enum.join(command, " "), else: command)
      )

    ~H"""
    <section id={@id} class="grid min-w-0 gap-1.5">
      <p class="text-caption font-semibold text-graphite">Input</p>
      <p :if={@description} class="text-ink">{@description}</p>
      <pre class="rounded-md bg-well px-3 py-2 font-mono text-code whitespace-pre-wrap text-ink wrap-anywhere">{@command}</pre>
    </section>
    """
  end

  defp asked(%{input: %{"old_string" => old, "new_string" => new}} = assigns)
       when is_binary(old) and is_binary(new) do
    lines =
      Enum.map(String.split(old, "\n"), &{:removed, &1}) ++
        Enum.map(String.split(new, "\n"), &{:added, &1})

    assigns = assign(assigns, lines: lines, path: assigns.input["file_path"])

    ~H"""
    <section id={@id} class="grid min-w-0 gap-1.5">
      <p class="text-caption font-semibold text-graphite">Input</p>
      <p :if={@path} class="font-mono text-code text-ink-2 wrap-anywhere">{@path}</p>
      <.diff lines={@lines} />
    </section>
    """
  end

  defp asked(%{input: %{"changes" => changes}} = assigns)
       when is_list(changes) or is_map(changes) do
    files =
      for {path, change} <- changed_files(changes) do
        diff = (is_map(change) && (change["diff"] || change["unified_diff"])) || ""

        lines =
          for line <- String.split(diff, "\n"),
              String.starts_with?(line, ["+", "-"]) and
                not String.starts_with?(line, ["+++", "---"]),
              do:
                {if(String.starts_with?(line, "+"), do: :added, else: :removed),
                 String.slice(line, 1..-1//1)}

        {path, lines}
      end

    assigns = assign(assigns, files: files)

    ~H"""
    <section id={@id} class="grid min-w-0 gap-1.5">
      <p class="text-caption font-semibold text-graphite">Input</p>
      <div :for={{path, lines} <- @files} class="grid min-w-0 gap-1">
        <p class="font-mono text-code text-ink-2 wrap-anywhere">{path}</p>
        <.diff :if={lines != []} lines={lines} />
      </div>
    </section>
    """
  end

  defp asked(assigns) do
    assigns = assign(assigns, rows: Activity.rows(assigns.input || %{}))

    ~H"""
    <section id={@id} class="grid min-w-0 gap-1.5">
      <p class="text-caption font-semibold text-graphite">Input</p>
      <p :if={@rows == []} class="text-graphite">No input.</p>
      <.rows :if={@rows != []} id={@id <> "-rows"} rows={@rows} />
    </section>
    """
  end

  defp changed_files(changes) when is_list(changes),
    do: for(%{"path" => path} = c <- changes, do: {path, c})

  defp changed_files(changes) when is_map(changes), do: Enum.to_list(changes)

  @doc """
  Rows of an input (`Ontic.Activity.rows/2`) as a two-column list: the key
  in graphite, the value as written, paths, URLs and patterns in mono, a
  value past 300 characters cut with Show all unless `full`.
  """
  attr :id, :string, required: true
  attr :rows, :list, required: true
  attr :full, :boolean, default: false

  def rows(assigns) do
    ~H"""
    <dl
      id={@id}
      class="grid min-w-0 grid-cols-rows gap-x-3 gap-y-1 text-meta"
    >
      <%= for {{key, value, mono?}, i} <- Enum.with_index(@rows) do %>
        <dt class="min-w-0 max-w-36 break-words text-graphite">{dotted(key)}</dt>
        <dd
          :if={@full or String.length(value) <= 300}
          class={[
            "min-w-0 text-ink wrap-anywhere whitespace-pre-wrap",
            mono? && "font-mono text-code"
          ]}
          phx-no-format
        >{value}</dd>
        <dd
          :if={!@full and String.length(value) > 300}
          class={["min-w-0 text-ink wrap-anywhere", mono? && "font-mono text-code"]}
        >
          <details id={"#{@id}-#{i}-more"} class="group/val">
            <summary class="cursor-pointer list-none [&::-webkit-details-marker]:hidden">
              <span class="whitespace-pre-wrap group-open/val:hidden" phx-no-format>{String.slice(value, 0, 300)}…</span>
              <span class="ml-1 font-sans text-caption font-semibold text-ink-2 group-open/val:hidden">
                Show all
              </span>
            </summary>
            <span class="whitespace-pre-wrap" phx-no-format>{value}</span>
          </details>
        </dd>
      <% end %>
    </dl>
    """
  end

  # A dotted key or name that breaks after its dots, never mid-word:
  # "fields.<wbr>summary", each part escaped.
  defp dotted(text) do
    text
    |> to_string()
    |> String.split(".")
    |> Enum.map_join(
      ".<wbr>",
      &(&1 |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string())
    )
    |> Phoenix.HTML.raw()
  end

  attr :lines, :list, required: true

  defp diff(assigns) do
    ~H"""
    <ul class="grid min-w-0 gap-0.5 rounded-md bg-well px-3 py-2 font-mono text-code">
      <li
        :for={{kind, text} <- @lines}
        data-diff={kind}
        class={[
          "flex gap-2 whitespace-pre-wrap",
          if(kind == :removed, do: "text-stuck-ink", else: "text-live-ink")
        ]}
      >
        <span aria-hidden="true" class="shrink-0">{if kind == :removed, do: "−", else: "+"}</span>
        <span class="sr-only">{if kind == :removed, do: "Removed: ", else: "Added: "}</span>
        <span class="min-w-0 wrap-anywhere">{text}</span>
      </li>
    </ul>
    """
  end

  attr :id, :string, required: true
  attr :state, :atom, required: true
  attr :raw, :map, required: true
  attr :words, :map, required: true

  # What came back, JSON first: a collection's count and first three, one
  # object's rows, then the raw JSON behind a tap; a shell's last lines,
  # other text's first lines, an error in full.
  defp returned(assigns) do
    output = assigns.raw[:output] || ""
    json = json_term(output)
    lines = output |> String.trim_trailing() |> String.split("\n")

    lines =
      if assigns.words[:tool] in ["Read", "NotebookRead"],
        do: Enum.map(lines, &Regex.replace(~r/^\s*\d+→/u, &1, "")),
        else: lines

    assigns =
      assign(assigns,
        output: output,
        digest: json && Activity.json_digest(output),
        json: json,
        lines: lines,
        failed?: assigns.raw[:status] == :failed,
        tail?: assigns.words[:shell?] == true
      )

    ~H"""
    <section id={@id} class="grid min-w-0 gap-1.5">
      <p class="mt-2 text-caption font-semibold text-graphite">Output</p>
      <%= cond do %>
        <% @state == :running and @output == "" -> %>
          <p id={@id <> "-running"} class="text-graphite">Running.</p>
        <% String.trim(@output) == "" -> %>
          <p id={@id <> "-empty"} class="text-graphite">No output.</p>
        <% @output == "[image]" -> %>
          <p class="text-graphite">Image</p>
        <% @failed? and !@json -> %>
          <pre
            id={@id <> "-error"}
            class="font-mono text-code whitespace-pre-wrap text-ink-2 wrap-anywhere"
          >{@output}</pre>
        <% @digest -> %>
          <%= if @digest[:count] do %>
            <p id={@id <> "-count"} class="text-ink">
              {@digest.count} {if @digest.count == 1, do: "result", else: "results"}{if @digest.count >
                                                                                          3,
                                                                                        do:
                                                                                          ". The first 3:",
                                                                                        else: ":"}
            </p>
            <ul class="grid gap-1.5">
              <li
                :for={line <- Activity.preview(@digest.items)}
                class="line-clamp-2 font-mono text-code text-ink-2 wrap-anywhere"
              >
                {line}
              </li>
            </ul>
          <% else %>
            <.rows
              id={@id <> "-rows"}
              rows={Enum.map(@digest.rows, fn {k, v} -> {k, v, false} end)}
            />
          <% end %>
          <details id={@id <> "-json"} class="group/json min-w-0">
            <summary class="o-ghost inline-flex min-h-(--o-hit) cursor-pointer list-none items-center gap-1.5 text-meta font-semibold text-ink desk:min-h-(--o-control-xs) [&::-webkit-details-marker]:hidden">
              <.icon name="hero-code-bracket-micro" class="size-3.5 text-icon" />
              <span class="group-open/json:hidden">Show raw JSON</span>
              <span class="hidden group-open/json:inline">Hide raw JSON</span>
              <span class="font-normal text-graphite">{size(@output)}</span>
            </summary>
            <.long_text id={@id <> "-json-body"} lines={pretty_lines(@json)} first={200} />
          </details>
        <% @tail? -> %>
          <.long_text id={@id <> "-text"} lines={@lines} last={12} />
        <% true -> %>
          <.long_text id={@id <> "-text"} lines={@lines} first={12} />
      <% end %>
    </section>
    """
  end

  attr :id, :string, required: true
  attr :lines, :list, required: true
  attr :first, :integer, default: nil
  attr :last, :integer, default: nil

  # Wrapped mono lines: the first or the last few, with Show all n lines
  # above a tail and below a head.
  defp long_text(assigns) do
    n = length(assigns.lines)
    keep = assigns.first || assigns.last

    shown =
      cond do
        n <= keep -> assigns.lines
        assigns.last -> Enum.take(assigns.lines, -keep)
        true -> Enum.take(assigns.lines, keep)
      end

    assigns =
      assign(assigns,
        n: n,
        long?: n > keep,
        shown: Enum.join(shown, "\n"),
        all: Enum.join(assigns.lines, "\n")
      )

    ~H"""
    <pre
      :if={!@long?}
      id={@id}
      class="font-mono text-code whitespace-pre-wrap text-ink-2 wrap-anywhere"
    >{@all}</pre>
    <details :if={@long?} id={@id <> "-more"} class="group/all grid min-w-0">
      <summary class="grid min-w-0 cursor-pointer list-none gap-1 [&::-webkit-details-marker]:hidden">
        <span
          :if={@last}
          class="o-ghost inline-flex min-h-(--o-hit) items-center text-meta font-semibold text-ink group-open/all:hidden desk:min-h-(--o-control-xs)"
        >
          Show all {@n} lines
        </span>
        <pre
          id={@id}
          class="font-mono text-code whitespace-pre-wrap text-ink-2 wrap-anywhere group-open/all:hidden"
        >{@shown}</pre>
        <span
          :if={@first}
          class="o-ghost inline-flex min-h-(--o-hit) items-center text-meta font-semibold text-ink group-open/all:hidden desk:min-h-(--o-control-xs)"
        >
          Show all {@n} lines
        </span>
      </summary>
      <pre class="font-mono text-code whitespace-pre-wrap text-ink-2 wrap-anywhere">{@all}</pre>
    </details>
    """
  end

  defp json_term(text) do
    trimmed = String.trim(text)

    with true <- String.starts_with?(trimmed, ["{", "["]),
         {:ok, term} when is_map(term) or is_list(term) <-
           Jason.decode(trimmed, objects: :ordered_objects) do
      term
    else
      _ -> nil
    end
  end

  defp pretty_lines(json), do: json |> Jason.encode!(pretty: true) |> String.split("\n")

  defp size(text), do: text |> byte_size() |> size_words()

  defp size_words(bytes) do
    cond do
      bytes < 1024 -> "#{bytes} B"
      bytes < 1024 * 1024 -> "#{round(bytes / 1024)} KB"
      true -> "#{Float.round(bytes / (1024 * 1024), 1)} MB"
    end
  end

  ## The since card

  @doc """
  The items of a since list as the since card shows them, each with a DOM
  id and a line: new facts by kind, changed facts, opened conflicts,
  workers, items waiting and quota-ended turns, the same data the context
  block reads (ontic.web.threads.req.since_card_before_session). A worker
  named by its ticket's title carries the ticket's ref, drawn muted after.
  """
  @spec since_items(map()) :: [
          %{:id => String.t(), :text => String.t(), optional(:ref) => String.t() | nil}
        ]
  def since_items(since) do
    Enum.map(since.kinds, fn k ->
      %{id: "since-kind-#{k.kind}", text: "#{k.count} new #{k.kind} #{plural("fact", k.count)}"}
    end) ++
      changed(since.changed) ++
      conflicts(since.conflicts) ++
      Enum.map(since.workers, fn w ->
        %{
          id: "since-worker-#{w.ticket_ref}",
          text: worker_line(w),
          ref: w[:title] && w.ticket_ref
        }
      end) ++
      waiting(since.pending) ++
      Enum.map(since.quota_turns, fn t ->
        %{
          id: "since-quota-#{t.seq}",
          text: "A reply stopped #{Stamp.at(t.ended_at)} because its profile ran out of quota."
        }
      end)
  end

  defp changed([]), do: []

  defp changed(list),
    do: [%{id: "since-changed", text: "#{length(list)} #{plural("fact", length(list))} changed"}]

  defp conflicts([]), do: []

  defp conflicts(list),
    do: [
      %{id: "since-conflicts", text: "#{length(list)} #{plural("conflict", length(list))} opened"}
    ]

  # "The worker on Fix the backfill start finished.", its ref drawn muted
  # after; "Worker app-y6v finished." when the ticket has no title.
  defp worker_line(w) do
    who =
      if w[:title],
        do: "The worker on #{w.title}",
        else: "Worker #{w.ticket_ref}"

    case {w.state, w.reason} do
      {"finished", _} ->
        "#{who} finished."

      {"stuck", _} ->
        "#{who} is stuck."

      {_ended, :ended_by_owner} ->
        "#{who} was ended by you."

      {_ended, :idle} ->
        "#{who} ended after sitting idle."

      _ended ->
        "#{who} ended."
    end
  end

  defp waiting([]), do: []

  defp waiting(list) do
    counts = list |> Enum.frequencies_by(& &1.kind) |> Enum.sort_by(&(-elem(&1, 1)))
    verb = if length(list) == 1, do: "waits", else: "wait"
    [%{id: "since-pending", text: "#{kinds_line(counts)} #{verb} on you"}]
  end

  @doc """
  Counts by pending item kind in words, the count first and the most first:
  "2 reports, 1 conflict and 1 hold".
  """
  @spec kinds_line([{atom() | String.t(), pos_integer()}]) :: String.t()
  def kinds_line(counts) do
    parts = Enum.map(counts, fn {kind, n} -> "#{n} #{plural(kind_noun(kind), n)}" end)

    case parts do
      [one] -> one
      parts -> Enum.join(Enum.drop(parts, -1), ", ") <> " and " <> List.last(parts)
    end
  end

  defp kind_noun(kind) when is_atom(kind), do: kind_noun(Atom.to_string(kind))
  defp kind_noun("agent_changed"), do: "agent change"
  defp kind_noun("grade_run"), do: "grade run"
  defp kind_noun("handover_step"), do: "handover step"

  defp kind_noun(kind) when kind in ~w(report digest conflict proposal hold note),
    do: kind

  defp kind_noun(_kind), do: "item"

  defp plural(word, 1), do: word
  defp plural(word, _n), do: word <> "s"

  @doc """
  The since card, rendered from Ontic's records before any session starts:
  what changed since the last visit, then the last session's reader link.
  At phone width it folds to one line that opens to the full list. With
  nothing since and no earlier session the thread is empty, and it shows
  a calm centered state over the composer instead (`#thread-empty`): the
  agent's mark, its name, where it runs and `first_line/2`.
  """
  attr :since, :map, required: true
  attr :thread, :map, required: true

  def since_card(assigns) do
    if empty_since?(assigns.since) do
      empty_here(assigns)
    else
      last = assigns.since.last

      assigns =
        assign(assigns,
          items: since_items(assigns.since.list),
          from: assigns.since.list.from,
          last:
            last &&
              %{
                path: ~p"/sessions/#{last.id}",
                harness: last.harness,
                at: last.started_at || last.inserted_at
              }
        )

      ~H"""
      <.since_box
        items={@items}
        from={@from}
        last={@last}
        first={first_line(@thread, @since.project)}
      />
      """
    end
  end

  defp empty_here(%{thread: thread} = assigns) do
    assigns =
      assign(assigns,
        mark: thread.mark,
        name: if(Thread.plain?(thread), do: Thread.title(thread), else: thread.name),
        runs: thread.runs && Map.put(thread.runs, :effort, runs_effort(thread)),
        line: first_line(thread, assigns.since.project)
      )

    empty_thread(assigns)
  end

  @doc """
  Whether a since has nothing to say: no items and no earlier session, so
  the thread is empty and `since_card/1` shows `#thread-empty`.
  """
  @spec empty_since?(map()) :: boolean()
  def empty_since?(since), do: is_nil(since.last) and since_items(since.list) == []

  @doc "A thread with no message yet: whose it is, what it runs on and a first `line`."
  attr :mark, :any, required: true
  attr :name, :string, required: true
  attr :runs, :map, default: nil
  attr :line, :string, required: true

  def empty_thread(assigns) do
    ~H"""
    <section
      id="thread-empty"
      aria-label="New conversation"
      class="flex flex-1 flex-col items-center justify-center gap-1.5 px-4 py-10 text-center"
    >
      <.agent_mark mark={@mark} size={56} harness={@runs && @runs.harness} class="mb-2" />
      <p class="text-body font-semibold text-ink">{@name}</p>
      <.runs_on
        :if={@runs}
        id="thread-empty-runs"
        harness={@runs.harness}
        model={@runs.model}
        effort={@runs[:effort]}
        profile={@runs.profile}
        domain={@runs.domain}
        class="text-meta text-graphite"
      />
      <p id="since-first" class="mt-2 max-w-(--o-measure) text-body-sm text-ink-2">{@line}</p>
    </section>
    """
  end

  @doc """
  The box of `since_card/1` from its parts, so the page of a linked thread draws the same one
  with what the thread's machine sent (ontic.web.threads.req.linked_since).
  """
  attr :items, :list, required: true, doc: "as from `since_items/1`"
  attr :from, :any, default: nil
  attr :last, :map, default: nil, doc: "the last session: `path`, `harness` and `at`"
  attr :first, :string, default: nil, doc: "the line where there was no session yet"

  def since_box(assigns) do
    summary = Enum.map_join(Enum.take(assigns.items, 3), ", ", & &1.text)
    assigns = assign(assigns, :summary, summary)

    ~H"""
    <section id="since-card" aria-label="Since you were here" class="py-2">
      <div class="overflow-hidden rounded-obj border border-line bg-raised shadow-xs">
        <div :if={@items != []} class="max-desk:hidden">
          <p class="flex items-center gap-2 border-b border-line bg-tray px-4 py-2.5 text-meta font-semibold text-ink">
            <.icon name={Ontic.Icons.of(:time)} class="size-4 text-icon" /> Since you were here
            <span :if={@from} class="font-normal text-graphite">
              {Stamp.stamp(@from)}
            </span>
          </p>
          <ul class="grid gap-1 px-4 py-3 text-body-sm">
            <li :for={item <- @items} id={item.id} class="flex items-center gap-2">
              <span class="size-1.5 shrink-0 rounded-round bg-icon" aria-hidden="true"></span>
              <span class="min-w-0 wrap-anywhere">
                {item.text} <ObjectComponents.ref_after :if={item[:ref]} ref={item.ref} />
              </span>
            </li>
          </ul>
        </div>
        <details :if={@items != []} id="since-fold" class="group/since desk:hidden">
          <summary class="flex min-h-(--o-hit) cursor-pointer list-none items-center gap-2 px-4 text-meta [&::-webkit-details-marker]:hidden">
            <.icon name={Ontic.Icons.of(:time)} class="size-4 shrink-0 text-icon" />
            <span class="min-w-0 flex-1 truncate">
              <b class="font-semibold">Since you were here:</b> {@summary}
            </span>
            <.icon
              name="hero-chevron-down-micro"
              class="size-4 shrink-0 text-icon transition-transform group-open/since:rotate-180"
            />
          </summary>
          <ul class="grid gap-1 border-t border-line px-4 py-3 text-body-sm">
            <li :for={item <- @items} id={"fold-" <> item.id} class="flex items-center gap-2">
              <span class="size-1.5 shrink-0 rounded-round bg-icon" aria-hidden="true"></span>
              <span class="min-w-0 wrap-anywhere">
                {item.text} <ObjectComponents.ref_after :if={item[:ref]} ref={item.ref} />
              </span>
            </li>
          </ul>
        </details>
        <p
          :if={@last}
          class={[
            "flex flex-wrap items-center gap-x-2 gap-y-1 px-4 py-3 text-meta text-graphite",
            @items != [] && "border-t border-line"
          ]}
        >
          <.icon name={Ontic.Icons.of(:time)} class="size-4 text-icon" />
          <span>Last session:</span>
          <.link
            navigate={@last.path}
            id="since-last-session"
            class="font-semibold text-ink underline underline-offset-2"
          >
            <.harness_name harness={@last.harness} />, {Stamp.stamp(@last.at)}
          </.link>
        </p>
        <p
          :if={!@last && @first}
          id="since-first"
          class={[
            "flex items-center gap-2 px-4 py-3 text-body-sm text-ink-2",
            @items != [] && "border-t border-line"
          ]}
        >
          <.icon name="hero-chat-bubble-left-ellipsis-micro" class="size-4 text-icon" />
          {@first}
        </p>
      </div>
    </section>
    """
  end

  @doc """
  The line a thread with no earlier session reads: "No sessions with Env PM
  yet. Your first message starts one." A project or standalone thread is
  one of several with its agent, so it invites the first message, and an
  untitled standalone one says that message names it.
  """
  @spec first_line(map(), String.t() | nil) :: String.t()
  def first_line(%Thread{agent: %{slug: "plain"}, project: nil}, _project),
    do: "Ask anything. If it turns into project work, it can move into that project."

  def first_line(%{record: %{project_id: nil, title: nil}}, _project),
    do: "Start a conversation. Your first message names this thread."

  def first_line(%{record: %{}} = thread, _project),
    do: "Start a conversation with #{Thread.the(thread)}."

  def first_line(thread, _project),
    do: "No sessions with #{thread.name} yet. Your first message starts one."

  @doc "The line a saved decision leaves above the composer, with its effects and Undo."
  attr :value, :string, required: true
  attr :change, :string, required: true

  attr :effects, :string,
    default: nil,
    doc: "the project's decisions, or nil when its page shows none"

  def decision_receipt(assigns) do
    ~H"""
    <details id="decision-receipt" class="min-w-0 text-meta text-graphite">
      <summary class="cursor-pointer truncate py-3">Decision saved · {@value}</summary>
      <p class="break-words text-ink">{@value}</p>
      <div class="flex flex-wrap gap-2">
        <.button
          :if={@effects}
          id="decision-effects"
          intent={:tertiary}
          navigate={@effects}
        >
          See effects
        </.button>
        <.button
          id="decision-undo"
          intent={:tertiary}
          phx-click="undo-decision"
          phx-value-change={@change}
        >
          Undo
        </.button>
      </div>
    </details>
    """
  end

  @doc "The line a kept sentence leaves above the composer, with Undo unless it was known."
  attr :words, :string, required: true
  attr :value, :string, required: true
  attr :change, :string, default: nil

  def memory_receipt(assigns) do
    ~H"""
    <div
      id="memory-receipt"
      role="status"
      class="flex min-w-0 items-center gap-2 py-3 text-meta text-graphite"
    >
      <p class="min-w-0 flex-1 break-words">
        {@words} · <span class="text-ink">{@value}</span>
      </p>
      <.button
        :if={@change}
        id="memory-undo"
        intent={:tertiary}
        phx-click="undo-memory"
        phx-value-change={@change}
      >
        Undo
      </.button>
    </div>
    """
  end

  @doc """
  The line an archived project thread reads above the composer, #thread-archived-line:
  what the archive means for the next message, and Bring back thread.
  """
  attr :record, :map, required: true

  def archived_line(assigns) do
    ~H"""
    <p
      id="thread-archived-line"
      class="mt-3 flex flex-wrap items-center gap-x-3 gap-y-2 rounded-obj border border-line bg-tray px-4 py-2.5 text-body-sm text-ink-2"
    >
      <.icon name="hero-archive-box-micro" class="size-4 shrink-0 text-icon" />
      <span class="min-w-0 flex-1 basis-56">
        This thread is archived. Your next message brings it back.
      </span>
      <.button
        id="archived-bring-back"
        type="button"
        size="sm"
        intent={:secondary}
        phx-click="unarchive_thread"
        phx-value-id={@record.id}
      >
        Bring back thread
      </.button>
    </p>
    """
  end

  @doc """
  The composer's quota gauge (ontic.web.threads.req.composer_quota),
  `#composer-quota`: one compact switch right after the composer's
  switches, shown while the thread's own profile is near a limit, used
  up, or ahead of pace on its weekly window. It draws
  `Controls.quota_meter/1` for the window closest to its limit ("81% 7d",
  stuck-ink at "100% 5h") and opens `quota_sheet/1` over the page, so it
  needs no dismiss. It takes no height of its own: on the desk it follows
  the switches on the card's bottom row, and on the phone it shares the
  one tools row under the field with them.

  `#composer-quota-anchor`, a zero-size mark at the card's top edge under
  the gauge's left edge, is what the desk popover follows, so it opens
  above the whole card, as the model and effort menus do, never over the
  field.
  """
  attr :window, :map, required: true, doc: "the warning window `OnticWeb.ThreadLive.Quota` read"

  def quota_gauge(assigns) do
    ~H"""
    <button
      id="composer-quota"
      type="button"
      data-level={Ontic.Usage.Pace.level(@window)}
      aria-haspopup="dialog"
      aria-controls="composer-quota-sheet"
      aria-expanded="false"
      aria-label={"#{@window.window} limit #{Ontic.Usage.Pace.percent(@window) || 100}% used. Show limits"}
      phx-click={open_sheet("composer-quota-sheet")}
      class={[String.replace(switch_trigger(), "w-full min-w-0", "w-auto"), "shrink-0"]}
    >
      <%!-- Absolute with no inset, it sits at the card's top edge
           (#composer-card positions) and the gauge's own left. --%>
      <span
        id="composer-quota-anchor"
        aria-hidden="true"
        class="pointer-events-none absolute top-0 -ml-2 block size-0"
      >
      </span>
      <.quota_meter
        id="composer-quota-meter"
        window={@window}
        reset={false}
        variant={:inline}
      />
    </button>
    """
  end

  @doc """
  What the quota gauge opens (ontic.web.threads.req.composer_quota),
  `#composer-quota-sheet` on `<.sheet width={:panel}>`, anchored to the
  gauge and held by the browser: the profile's tag, a `quota_meter/1` for
  each of its default windows with its pace tick and reset, then one
  Switch row for each profile of the thread's harness the thread may run
  on with more headroom, roomiest first with what it has left, and a link
  to /usage. A row sends `pick_model` as the model switch's Profile group
  does and closes the sheet.
  """
  attr :quota, :map,
    required: true,
    doc: "`OnticWeb.ThreadLive.Quota.read/3`'s map with the `pair` it was read for"

  attr :thread, :map, default: nil, doc: "nil for a linked machine's"
  attr :pairs, :list, required: true
  attr :profile_domains, :map, default: %{}

  def quota_sheet(assigns) do
    # The pair the quota was read for: a worker's own session, never its template.
    {harness, profile} = assigns.quota.pair
    model = assigns.thread && current_runs(assigns.thread).model
    runs = %{harness: harness, profile: profile, model: model}

    roomier =
      for choice <-
            OnticWeb.ThreadLive.Quota.roomier(
              assigns.pairs,
              runs.harness,
              runs.profile,
              assigns.quota.headroom
            ) do
        Map.put(choice, :value, room_pick(assigns.pairs, runs, choice.profile))
      end

    assigns = assign(assigns, runs: runs, roomier: roomier)

    ~H"""
    <.sheet
      id="composer-quota-sheet"
      trigger="#composer-quota"
      anchor="#composer-quota-anchor"
      follow
      align={:start}
      width={:panel}
      role="dialog"
      aria-labelledby="composer-quota-title"
    >
      <p id="composer-quota-title" class="flex flex-wrap items-center gap-2 text-meta text-graphite">
        <.harness_mark harness={@runs.harness} />
        <.profile_tag profile={@runs.profile} domain={@quota.domain} />
        <span>Limits</span>
      </p>
      <ul id="composer-quota-windows" class="grid gap-2">
        <li :for={window <- @quota.windows} id={"composer-quota-" <> window.window}>
          <.quota_meter id={"composer-quota-" <> window.window <> "-meter"} window={window} />
        </li>
      </ul>
      <div
        :if={@roomier != []}
        id="composer-quota-switch"
        class="grid gap-1 border-t border-line pt-3"
      >
        <p class="text-meta font-semibold text-graphite">Switch to a profile with more room</p>
        <.button
          :for={choice <- @roomier}
          id={"composer-quota-switch-" <> choice.profile}
          type="button"
          intent={:tertiary}
          size="sm"
          phx-click={
            JS.push("pick_model", value: %{pick: choice.value})
            |> close_sheet("composer-quota-sheet")
          }
          class="-mx-3 justify-start gap-2 text-start"
        >
          <.profile_tag
            profile={choice.profile}
            domain={Map.get(@profile_domains, {@runs.harness, choice.profile})}
            class="whitespace-nowrap"
          />
          <span class="ml-auto pl-3 whitespace-nowrap tabular-nums">{choice.left}% left</span>
        </.button>
      </div>
      <.link
        :if={@thread}
        id="composer-quota-usage"
        navigate="/usage"
        class="justify-self-start text-meta font-semibold text-ink underline decoration-line underline-offset-4 hover:decoration-ink"
      >
        Open Usage
      </.link>
    </.sheet>
    """
  end

  # A linked machine says itself what a move to one of its logins takes.
  defp room_pick(pairs, %{harness: harness} = runs, profile) do
    case Enum.find(pairs, &({&1.harness, &1.profile} == {harness, profile})) do
      %{value: value} ->
        value

      _here ->
        models = Models.models(harness, profile)
        model = if runs.model in models, do: runs.model, else: List.first(models) || runs.model
        "#{harness}:#{profile}:#{model}"
    end
  end

  ## The composer

  @doc """
  The composer row: the field, Send or Stop, and the card's tools. On the
  phone the card is two rows, the field with Send, then the switches, the
  quota gauge, commands and Attach, and nothing stands beside it: the
  header's back link goes to Threads with the waiting count, and its More
  carries Jump to a turn and Session info, so the card keeps the dock's
  whole width. The dock is opaque canvas with a fade a full line tall above it,
  so what scrolls under it never ends in a hard cut, and the ask pill stands in the
  dock's own flow above the card, so it never covers an entry. Enter sends except on narrow touch
  screens. Shift+Enter adds a line. Cmd+Enter or Ctrl+Enter sends everywhere.
  An empty draft sends nothing (the .Composer hook). A message
  sent while the socket is down waits in the thread and goes out after the
  reconnect. Past the reconnect banner's grace (html's data-offline, the
  \`offline\` variant) the row says so. The draft and its message id live in the browser;
  the server clears them by pushing \`composer:sent\` once the session took
  the message.
  """
  attr :slug, :string, required: true
  attr :running, :boolean, default: false
  attr :placeholder, :string, required: true
  attr :error, :string, default: nil
  attr :failure, :map, default: nil, doc: "a failed start's Diagnose, with the error"

  attr :refusal, :string,
    default: nil,
    doc:
      "a switch that was refused, as `<.refusal>` inside the card above the switches; never a toast"

  attr :waiting, :integer,
    default: 0,
    doc:
      "unused: the thread header's back link carries the count; a remote thread still passes it"

  attr :images, :list, default: []
  attr :image_upload, :any, default: nil
  attr :image_error, :string, default: nil

  attr :chips, :list,
    default: nil,
    doc:
      "the quotes and files above the field (`Controls.composer_chips/1`); nil leaves out chips, the selection's Quote pill and file attachments, and without `image_upload` there are quotes alone"

  attr :file_upload, :any,
    default: nil,
    doc: "the other files' upload, beside the images', once the page allowed it"

  attr :no_files, :string,
    default: "This thread takes no files.",
    doc: "what a dropped or pasted file is told where there is no `image_upload`"

  attr :harness, :atom, default: nil, doc: "the thread's harness, for the PDF chip's note"
  attr :quote_author, :string, default: nil, doc: "the agent's name a quote of its reply carries"
  attr :quote_mark, :any, default: nil, doc: "the agent's mark a quote of its reply wears"

  attr :slash, :boolean,
    default: false,
    doc:
      "draws the slash menu (#slash-menu) over the field, its options from the page's slash:catalog push, and on the phone its / button"

  attr :in_thread, :boolean,
    default: true,
    doc:
      "false on a page outside a thread: no threads link or Session info, no safe-area pad, since the tab bar holds it, and a send hands the draft to the thread (composer:handoff)"

  slot :controls,
    doc:
      "the quick switches (`model_switch/1`, `effort_switch/1`), in #composer-switch on the card's bottom edge under the field"

  attr :off, :string,
    default: nil,
    doc: "why the compact composer's Send is disabled"

  attr :new, :boolean,
    default: false,
    doc: "whether New just opened this thread, so what they typed on Home comes along"

  attr :new_thread, :any,
    default: false,
    doc:
      "offers Send in a new thread in a menu beside Send; words stand under it, as for one that gets a worktree"

  attr :keep_row, :boolean,
    default: true,
    doc: "keeps a row free above the field; false on a thread with no message yet"

  attr :hint, :boolean,
    default: true,
    doc:
      "draws the desk's Enter hint under the card; a thread passes false once it holds a message, since they have seen it work"

  attr :quota, :map,
    default: nil,
    doc:
      "the thread's own warning window (`OnticWeb.ThreadLive.Quota`), drawn as the quota gauge in the card's bottom row"

  attr :collapse_on_scroll, :boolean, default: false
  attr :session, :map, default: nil
  attr :live, :boolean, default: false

  attr :asks_open, :integer,
    default: 0,
    doc: "how many of the thread's questions wait, also those the page has no card of"

  attr :open_asks, JS, default: nil, doc: "opens them over the page"

  slot :return, doc: "the button to the newest message"
  slot :question, doc: "what another agent asks; unlike `above_card` it stays while they type"
  slot :above_card

  attr :size, :atom, default: :full, values: [:full, :compact]
  attr :submit, :string, default: nil, doc: "the compact composer's submit event"
  attr :accepted, :string, default: nil, doc: "the compact composer's event to clear its field"
  attr :field_name, :string, default: "text"
  slot :inner_block, doc: "what else the compact composer's form holds, over the field"

  def composer(%{size: :compact} = assigns) do
    ~H"""
    <.form
      for={to_form(%{}, as: nil)}
      id={@slug <> "-form"}
      phx-submit={@submit}
      phx-hook=".CompactComposer"
      data-accepted={@accepted}
      data-placeholder={@placeholder}
      class="relative shrink-0 border-t border-line px-4 pt-3 pb-safe-sheet"
    >
      {render_slot(@inner_block)}
      <.composer_card id={@slug <> "-card"}>
        <.composer_field id={@slug} name={@field_name} placeholder={@placeholder} />
        <.composer_send id={@slug <> "-send"} disabled={@off != nil} />
      </.composer_card>
    </.form>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".CompactComposer">
      const phoneKeys = () => document.documentElement.hasAttribute("data-phone-keys")

      export default {
        mounted() {
          this.input = this.el.querySelector("textarea")
          this.grower = this.el.querySelector("[data-value]")
          this.input.addEventListener("input", () => this.grow())
          this.input.addEventListener("keydown", e => {
            if (e.isComposing || e.keyCode === 229) return
            if (e.key !== "Enter" || e.altKey) return
            if (!e.metaKey && !e.ctrlKey && (e.shiftKey || phoneKeys())) return
            e.preventDefault()
            const button = this.el.querySelector("button[type=submit]")
            if (!button.disabled && this.input.value.trim()) this.el.requestSubmit(button)
          })
          // With the text that was accepted, what they wrote since then stays.
          this.handleEvent(this.el.dataset.accepted, ({text} = {}) => {
            if (text != null && this.input.value.trim() !== text) return
            this.input.value = ""
            this.grow()
          })
        },
        updated() {
          this.input.placeholder = this.el.dataset.placeholder
          this.input.setAttribute("aria-label", this.el.dataset.placeholder)
        },
        grow() { this.grower.dataset.value = this.input.value },
      }
    </script>
    """
  end

  def composer(assigns) do
    ~H"""
    <div
      id="composer-dock"
      phx-hook={@collapse_on_scroll && "#{inspect(__MODULE__)}.ComposerDock"}
      data-band="bottom"
      data-drop-active="false"
      class={[
        "sticky bottom-0 layer-sticky pt-2 desk:pb-4",
        "desk:draft-viewer-open:layer-sheet",
        if(@in_thread,
          do: [
            "bg-canvas px-3 pb-safe desk:px-6",
            "before:pointer-events-none before:absolute before:inset-x-0 before:bottom-full before:h-8 before:bg-linear-to-t before:from-canvas before:to-transparent"
          ],
          else: [
            "bg-linear-to-t from-canvas from-70% to-transparent pt-4 pb-2",
            SessionComponents.tabbar_fill()
          ]
        )
      ]}
    >
      <%!-- Reserve the row above the field for the question and the way to the newest message.
           When both kinds of questions wait, the ask pill gets its own row.
           A narrow row has no room for the way to the newest message beside
           either, so the ask pill gets its own row there too, and beside a
           question that button does as well. --%>
      <%!-- The band also takes Quote from the selection's bar and opens a
           message's menu (.SelectionQuote). --%>
      <div
        id="dock-band"
        phx-hook=".SelectionQuote"
        data-quote-author={@chips && @quote_author}
        class={[
          "@container pointer-events-none mx-auto flex max-w-(--o-layout-column) flex-wrap items-center gap-3 desk:gap-x-5",
          @in_thread && @keep_row && "mb-2 min-h-(--o-hit) desk:min-h-(--o-control)"
        ]}
      >
        <div
          id="ask-pill"
          phx-hook=".AskPill"
          phx-update="ignore"
          data-waiting={@asks_open}
          data-open={@open_asks}
          class={[
            "hidden min-w-0 flex-1 justify-center has-[button]:flex",
            "band-question:basis-full max-desk:band-question:mb-2",
            "@max-2xl:band-return:basis-full",
            !@in_thread && "pb-2"
          ]}
        >
          <template><.ask_pill /></template>
        </div>
        {render_slot(@return)}
        {render_slot(@question)}
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".AskPill">
        // While an object waiting on the owner (an ask, a hold, a sign-off) is
        // out of view, a pill above the composer names the oldest hidden one
        // in the thread by its action (data-pill, "Allow git push") and
        // points toward it; two or more read "n waiting on you". In view means inside the band they read,
        // between the sticky top ([data-band=top]) and the dock
        // ([data-band=bottom]), not behind either. A tap opens it in the workbench
        // beside the thread, and while that is open only what it does not list has a pill, such
        // as an ask to move the thread. While any waiting object
        // shows in that band (in the thread, pinned or on Home) the pill
        // stays away, so it never sits on that object's title or its
        // actions. The pill is Surfaces.ask_pill/1, cloned from the
        // template. A tap on one the workbench has no place for hands it to the one Reveal hook
        // (#ask-reveal below), which sends ontic:reveal before it scrolls,
        // so ThreadScroll lets go and a stream never pulls it back, lands
        // it in the band, focuses it and flashes it once the scroll arrives.
        // The tap raises phx:ask:reveal on window, the event a
        // push_event("ask:reveal") would raise, which Reveal's on= listens
        // for. A busy thread drops its oldest rows, and the page of an older
        // turn has none of the newest, so an ask can wait with no card here.
        // The server's count (data-waiting) then says how many wait, and a tap
        // opens them over the page (data-open). An answer takes its card away a
        // moment before the count, so a card is missing only after GRACE ms.
        // The dialog's own cards never count.
        // With nothing pending it measures nothing, so a delta or a
        // keystroke forces no layout here
        // (ontic.web.threads.req.typing_off_layout).
        const GRACE = 1500
        const PENDING = "section[data-pill][data-status='pending']:not(#shell-quick-act *)"
        const ROWS = "#entries " + PENDING
        const shown = el => { const r = el.getBoundingClientRect(); return r.width > 0 && r.height > 0 }
        const edges = (selector, side) => [...document.querySelectorAll(selector)].filter(shown).map(el => el.getBoundingClientRect()[side])
        export default {
          mounted() {
            this.template = this.el.querySelector("template")
            this.scroller = document.getElementById("main") || document.scrollingElement
            this.queue = () => { this.frame ||= requestAnimationFrame(() => { this.frame = null; this.draw() }) }
            this.mo = new MutationObserver(this.queue)
            const thread = document.getElementById("thread")
            if (thread) this.mo.observe(thread, {childList: true, subtree: true, attributes: true, attributeFilter: ["data-status", "data-workbench-open"]})
            this.scroller.addEventListener("scroll", this.queue, {passive: true})
            window.addEventListener("resize", this.queue)
            window.visualViewport?.addEventListener("resize", this.queue)
            window.visualViewport?.addEventListener("scroll", this.queue)
            window.addEventListener("ontic:layers", this.queue)
            // A dock that grows can hide the object they had in view.
            this.ro = new ResizeObserver(this.queue)
            this.ro.observe(this.el.closest("[data-band=bottom]"))
            this.draw()
          },
          updated() { this.queue() },
          destroyed() {
            clearTimeout(this.timer)
            this.mo.disconnect()
            this.ro.disconnect()
            this.scroller.removeEventListener("scroll", this.queue)
            window.removeEventListener("resize", this.queue)
            window.visualViewport?.removeEventListener("resize", this.queue)
            window.visualViewport?.removeEventListener("scroll", this.queue)
            window.removeEventListener("ontic:layers", this.queue)
            if (this.frame) cancelAnimationFrame(this.frame)
          },
          band() {
            return {
              top: Math.max(0, ...edges("[data-band=top]", "bottom")),
              bottom: Math.min(window.innerHeight, ...edges("[data-band=bottom]", "top")),
            }
          },
          // How many wait with no card among the rows, once they do for GRACE ms.
          missing(cards) {
            const count = Number(this.el.dataset.waiting) - cards
            if (count > 0) {
              this.timer ||= setTimeout(() => { this.late = true; this.queue() }, GRACE)
              return this.late ? count : 0
            }
            clearTimeout(this.timer)
            this.timer = null
            this.late = false
            return 0
          },
          draw() {
            // The open workbench lists what has a marker in the thread, and what has no card here.
            const bench = !!document.querySelector("#thread-workbench[data-state=open]")
            const waits = [...document.querySelectorAll(PENDING)].filter(el => !bench || !el.dataset.marker)
            const missing = bench ? 0 : this.missing(document.querySelectorAll(ROWS).length)
            if (!missing && !waits.length) {
              this.target = null
              this.el.querySelector("#ask-pill-button")?.remove()
              return
            }
            const {top, bottom} = this.band()
            const seen = el => { const r = el.getBoundingClientRect(); return r.bottom > top && r.top < bottom }
            const objects = waits.filter(shown)
            const hidden = objects.filter(el => el.closest("#entries, #remote-holds") && !seen(el))
            const first = objects.some(seen) ? null : hidden[0]
            const show = first || (missing > 0 && !objects.some(seen))
            const count = missing + hidden.length
            const words = show && (missing || count > 1 ? count + " waiting on you" : first.dataset.pill)
            const dir = show && (!missing && first.getBoundingClientRect().bottom <= top ? "up" : "down")
            this.target = first
            this.over = missing > 0
            const now = this.el.querySelector("#ask-pill-button")
            if (now && show && now.dataset.dir === dir && now.dataset.words === words) return
            now?.remove()
            if (!show) return
            const button = this.template.content.firstElementChild.cloneNode(true)
            button.dataset.dir = dir
            button.dataset.words = words
            button.querySelector("[data-pill-text]").textContent = words
            button.addEventListener("click", () => this.reveal())
            this.el.append(button)
          },
          reveal() {
            const marker = this.target?.dataset.marker
            if (marker || this.over) {
              window.dispatchEvent(new CustomEvent("ontic:interaction", {detail: {reason: "workbench", on: true}}))
              this.pushEvent("open_workbench", {id: marker || "oldest"}, ({open}) => {
                if (!open && this.over) this.js().exec(this.el.dataset.open)
              })
            } else if (this.target) window.dispatchEvent(new CustomEvent("phx:ask:reveal", {detail: {id: this.target.id}}))
          },
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".SelectionQuote">
        import {imageAt} from "@/js/images.js"
        const MESSAGE = "#entries [data-entry=agent], #entries [data-entry=you]"
        const within = node => (node?.nodeType === 1 ? node : node?.parentElement)?.closest(MESSAGE)
        // A message's context menu (ontic.web.threads.req.message_menu): a
        // right click on their prompt or on a finished reply, or a tap on a
        // reply's More actions, asks the page for #msg-ctx-menu at the
        // point. A reply's messages open their turn's run, so a turn still
        // running has none. Text selected in the message, or Shift, keeps
        // the browser's own menu, as the Quote pill serves a selection.
        const ENTRY = "#entries > [id^=entry-]"
        const runOf = wrapper => {
          for (let el = wrapper; el; el = el.nextElementSibling) {
            if (el !== wrapper && el.querySelector(":scope > [data-entry=you]")) return null
            const more = el.querySelector(":scope > :is([data-entry=agent], [data-entry=run]) [data-msg-more]")
            if (more) return more.dataset.msgMore
          }
          return null
        }
        export default {
          mounted() {
            this.onMenu = e => {
              if (e.shiftKey) return
              const message = e.target.closest?.("#entries [data-entry=you], #entries [data-entry=agent], #entries [data-entry=run]")
              const wrapper = message?.closest(ENTRY)
              if (!wrapper) return
              const selection = document.getSelection()
              if (selection && !selection.isCollapsed && selection.toString().trim() !== "" && within(selection.anchorNode)) return
              const at = {x: Math.round(e.clientX), y: Math.round(e.clientY)}
              // A link the reply drew to a project, agent, thread or session
              // leads the menu with its own items, named by its href.
              const entity = e.target.closest?.("a[data-entity]")?.getAttribute("href")
              if (entity) at.entity = entity
              // So does an image. One that is open in the viewer has the page's menu.
              if (e.target.closest?.(".o-sheet")) return
              at.image = imageAt(e.target)
              if (message.dataset.entry === "you") {
                const text = (message.querySelector("p[data-bubble]") || message.querySelector("[data-brief] > p") || message.querySelector("[data-annotation]"))?.textContent || ""
                e.preventDefault()
                this.pushEvent("msg_ctx_open", {kind: "you", id: wrapper.id.slice(6), text, ...at})
              } else {
                const run = runOf(wrapper)
                if (!run && !entity) return
                e.preventDefault()
                this.pushEvent("msg_ctx_open", {kind: "run", id: run, ...at})
              }
            }
            this.onMore = e => {
              const more = e.target.closest?.("[data-msg-more]")
              // A tap on a lit More closes its menu, as the pointer down did.
              if (!more || more.getAttribute("aria-expanded") === "true") return
              const r = more.getBoundingClientRect()
              this.pushEvent("msg_ctx_open", {kind: "run", id: more.dataset.msgMore, opener: more.id, x: Math.round(r.left), y: Math.round(r.bottom + 4), up: Math.round(r.top - 4)})
            }
            document.addEventListener("contextmenu", this.onMenu)
            document.addEventListener("click", this.onMore)
            // Quote, from the bar beside the text they selected
            // (assets/js/selection_bar.js).
            this.onQuote = e => this.quote(e.detail)
            window.addEventListener("ontic:quote", this.onQuote)
          },
          destroyed() {
            document.removeEventListener("contextmenu", this.onMenu)
            document.removeEventListener("click", this.onMore)
            window.removeEventListener("ontic:quote", this.onQuote)
          },
          quote({body, by}) {
            const label = by === "owner" ? "You" : this.el.dataset.quoteAuthor
            if (!label) return
            this.pushEvent("chip-add", {kind: "quote", label, by, body})
            const input = document.getElementById("composer-input")
            input?.dispatchEvent(new CustomEvent("composer:reopen", {bubbles: true}))
            input?.focus({preventScroll: true})
          },
        }
      </script>
      <.reveal id="ask-reveal" on="ask:reveal" />
      <%!-- One minmax(0, 1fr) column: a long switch label truncates instead
           of widening the dock past a 390 px screen. --%>
      <form
        id="composer"
        phx-hook=".Composer"
        data-thread={@slug}
        data-placeholder={@placeholder}
        data-in-thread={to_string(@in_thread)}
        data-running={to_string(@running)}
        data-session={to_string(@live)}
        data-image-budget={@image_upload && Ontic.Attachments.max_bytes()}
        data-chips={@chips && "true"}
        data-files={@chips && @image_upload && "true"}
        data-no-files={!@image_upload && @no_files}
        data-new={@new && "true"}
        data-new-thread={@new_thread && "true"}
        class="mx-auto grid max-w-(--o-layout-column) grid-cols-1 gap-1.5"
      >
        <div
          :if={@image_upload}
          id="composer-image-drop"
          class="hidden items-center gap-2 rounded-lg border border-edge bg-raised px-3 py-2 text-body-sm text-ink in-data-[drop-active=true]:flex"
        >
          <.icon name={if @chips, do: "hero-paper-clip", else: "hero-photo"} class="size-5" />
          {if @chips, do: "Drop images or files to attach", else: "Drop images to attach"}
        </div>
        <%!-- Why a file did not attach, which the browser alone knows. Not on the shelf: it
             scrolls sideways, and its end is out of view. --%>
        <div id="composer-refused" phx-update="ignore" hidden>
          <p class="flex w-fit max-w-full items-center gap-1 rounded-lg border border-edge bg-raised px-2 text-caption text-stuck-ink">
            <span role="alert"></span>
            <.icon_button icon="hero-x-mark" label="Dismiss" size="sm" />
          </p>
        </div>
        <div
          id="composer-shelf"
          class="o-edge-fade flex min-w-0 gap-2 overflow-x-auto overscroll-x-contain"
        >
          <template id="preparing-slot">
            <li class="flex items-center gap-2 rounded-lg border border-edge bg-raised px-2">
              <div data-words class="grid min-w-0 flex-1 gap-1">
                <span class="truncate text-meta font-semibold text-ink"></span>
                <span class="text-caption text-graphite" role="status">Preparing</span>
                <progress aria-label="Preparing"></progress>
              </div>
              <.icon_button icon="hero-x-mark" label="Remove" size="sm" />
            </li>
          </template>
          <ul id="composer-preparing" class="contents" phx-update="ignore" aria-label="Preparing">
          </ul>
          <ul
            :if={@image_upload && (@images != [] || @image_upload.entries != [])}
            id="composer-images"
            data-image-gallery
            class="contents"
            aria-label="Attached images"
          >
            <% {draft_pos, draft_count} = raster_positions(@images) %>
            <li
              :for={{image, n} <- Enum.with_index(@images)}
              id={"draft-" <> image.id}
              data-draft-image
              class="flex min-w-0 max-w-full items-center gap-2 rounded-lg border border-edge bg-raised p-1.5"
            >
              <.image_thumbnail
                :if={image.mime != "image/svg+xml"}
                id={"draft-#{image.id}"}
                image={image}
                draft
                gallery_index={Map.get(draft_pos, n, 0)}
                gallery_count={draft_count}
              />
              <.icon :if={image.mime == "image/svg+xml"} name="hero-document" class="size-5 shrink-0" />
              <div data-words class="grid min-w-0 gap-0.5">
                <span data-image-name class="truncate text-meta font-semibold text-ink">
                  {image.name}
                </span>
                <span class="text-caption text-graphite">{image_size(image.bytes)}</span>
              </div>
              <.icon_button
                id={"remove-" <> image.id}
                icon="hero-x-mark"
                label={"Remove #{image.name}"}
                size="sm"
                phx-click="remove_image"
                phx-value-id={image.id}
              />
            </li>
            <li
              :for={entry <- @image_upload.entries}
              data-uploading-image
              class="flex min-w-0 max-w-full items-center gap-2 rounded-lg border border-edge bg-raised p-1.5"
            >
              <div data-words class="grid min-w-0 flex-1 gap-1">
                <p class="truncate text-meta font-semibold text-ink">{entry.client_name}</p>
                <.upload_percent :if={upload_errors(@image_upload, entry) == []} entry={entry} />
                <p
                  :for={error <- upload_errors(@image_upload, entry)}
                  role="alert"
                  class="text-meta text-stuck-ink"
                >
                  {Ontic.Attachments.message(error)}
                </p>
                <progress
                  :if={upload_errors(@image_upload, entry) == []}
                  max="100"
                  value={entry.progress}
                  aria-label={"Upload #{entry.client_name}"}
                  class="max-w-full"
                />
              </div>
              <.icon_button
                icon="hero-x-mark"
                label={"Remove #{entry.client_name}"}
                size="sm"
                phx-click="cancel_image"
                phx-value-ref={entry.ref}
              />
            </li>
          </ul>
          <.composer_chips
            :if={@chips}
            chips={@chips}
            upload={@file_upload}
            harness={@harness}
            mark={@quote_mark}
          />
          <p
            :if={@image_error}
            id="composer-image-error"
            role="alert"
            class="flex items-center gap-1 rounded-lg border border-edge bg-raised px-2 text-caption text-stuck-ink"
          >
            <span class="max-h-full overflow-y-auto">{@image_error}</span>
            <.icon_button
              icon="hero-x-mark"
              label="Remove error"
              size="sm"
              phx-click="validate_images"
            />
          </p>
          <p
            :for={error <- (@image_upload && upload_errors(@image_upload)) || []}
            role="alert"
            class="text-meta text-stuck-ink"
          >
            {image_upload_error(error)}
          </p>
        </div>
        <div id="composer-recovery" phx-update="ignore" hidden>
          <div class="flex w-fit items-center gap-1 rounded-lg bg-well pl-3 text-meta text-ink">
            <span role="status"></span>
            <.button id="composer-restore" type="button" intent={:tertiary} size="sm">
              Restore
            </.button>
            <.icon_button id="composer-dismiss" icon="hero-x-mark" label="Dismiss" size="sm" />
          </div>
        </div>
        <div id="composer-stash-note" phx-update="ignore" hidden>
          <p class="px-1 text-caption text-graphite">
            Stashed prompt ready · press <.shortcut_key action="draft" /> on an empty field to restore
          </p>
        </div>
        <template id="composer-pending">
          <div class="flex flex-col items-end gap-1" role="status" aria-label="Sending">
            <div
              data-pending-attachments
              class="hidden max-w-(--o-layout-bubble) flex-wrap justify-end gap-1.5"
            >
            </div>
            <p
              data-bubble
              class="max-w-(--o-layout-bubble) rounded-bubble rounded-br-tail bg-bubble px-4 py-2.5 text-prose whitespace-pre-wrap text-on-bubble wrap-anywhere"
            >
            </p>
            <span class="flex items-center gap-1.5 text-caption text-graphite">
              <.icon name={Ontic.Icons.of(:queued)} class="size-4 text-graphite" />
              <span data-pending-note hidden></span>
            </span>
          </div>
        </template>
        <%!-- On the phone what stands above the card (the workers) leads the
             dock, so the attachments sit right on the card they go with. --%>
        <div :if={@above_card != []} id="composer-above" class="min-w-0 max-desk:-order-1">
          {render_slot(@above_card)}
        </div>
        <div id="composer-row" class="relative flex items-end gap-2">
          <.combobox
            :if={@slash}
            id="slash-menu"
            label="Commands"
            for="#composer-input"
            prefix="/"
            anywhere
            sigils={if(@harness == :codex, do: "/$", else: "/")}
            event="slash:catalog"
            empty="No command matches."
            loading="Loading commands"
            up
            class="absolute inset-x-0 top-0"
          />
          <.composer_card
            id="composer-card"
            data-controls={@controls != []}
            class={[
              "desk:pl-5.75",
              @controls != [] && "flex-wrap"
            ]}
          >
            <.composer_field id="composer" name="text" placeholder={@placeholder} />
            <.refusal :if={@refusal} id="composer-refusal" class="mr-2.5 basis-full">
              {@refusal}
            </.refusal>
            <%!-- The tools draw no box of their own on the desk, where they
                 sit on the card's bottom row as before. On the phone they
                 are one row under the field and Send that never wraps: the
                 model's name truncates first (app.css). --%>
            <div id="composer-tools" class="contents">
              <%!-- The field's row is whole while the switches show (app.css),
                   so the field's ignored container never changes its class. --%>
              <div
                :if={@controls != []}
                id="composer-switch"
                class="-ml-2.5 flex min-w-0 flex-auto items-center gap-0.5 self-center"
              >
                {render_slot(@controls)}
              </div>
              <div :if={@quota} id="composer-quota-slot" class="flex shrink-0 self-center">
                <.quota_gauge window={@quota} />
              </div>
              <OnticWeb.Components.ThreadTrustComponents.context_headroom
                :if={@session}
                session={@session}
                live={@live}
              />
              <input
                :if={@image_upload}
                id="composer-image-picker"
                type="file"
                accept={if(!@chips, do: "image/*,.heic,.heif")}
                multiple
                hidden
              />
              <.icon_button
                :if={@slash}
                id="composer-slash"
                icon="hero-command-line"
                label="Show commands"
                tone={:secondary}
                aria-controls="slash-menu-list"
                expanded={false}
                phx-click={JS.dispatch("combobox:open", to: "#slash-menu")}
                class="desk:hidden aria-expanded:bg-hover"
              />
              <.icon_button
                :if={@image_upload}
                id="composer-add-image"
                icon={if @chips, do: "hero-paper-clip", else: "hero-photo"}
                label={if @chips, do: "Attach images or files", else: "Attach images"}
                tone={:secondary}
                phx-click={JS.dispatch("click", to: "#composer-image-picker")}
              />
            </div>
            <.composer_send id="composer-send" />
            <.icon_button
              id="composer-stop"
              icon="hero-stop-mini"
              label="Stop"
              tone={:secondary}
              phx-click="stop"
            />
            <%!-- .Composer checks the way that Send takes now. --%>
            <.menu :if={@new_thread} id="composer-more" label="How to send" up class="-ml-1.5">
              <:trigger
                label="More ways to send"
                hide_chevron
                class="grid h-(--o-hit) w-6 place-items-center rounded-lg text-icon hover:bg-well desk:h-9"
              >
                <.icon name="hero-chevron-down-micro" class="size-4" />
              </:trigger>
              <:item
                id="composer-send-here"
                shortcut="↵"
                checked
                on_pick={JS.dispatch("composer:send", to: "#composer")}
              >
                <span class="min-w-0 flex-1">Send</span>
              </:item>
              <:item
                id="composer-send-new"
                shortcut="⌘⌥↵"
                checked
                on_pick={JS.dispatch("composer:send", to: "#composer", detail: %{new: true})}
              >
                <span class="grid min-w-0 flex-1">
                  Send in a new thread
                  <span :if={is_binary(@new_thread)} class="text-caption text-graphite">
                    {@new_thread}
                  </span>
                </span>
              </:item>
            </.menu>
          </.composer_card>
        </div>
        <div :if={@harness == :claude} class="desk:hidden">
          <p id="composer-fast-cost" role="status" class="hidden px-1 text-meta text-ink-2">
            {fast_cost()}.
          </p>
        </div>
        <p
          id="composer-offline"
          role="status"
          class="hidden px-1 text-meta font-semibold text-ink-2 offline:block"
        >
          No connection. What you send goes out when it is back.
        </p>
        <.failure :if={@error && @failure} id="composer-error" failure={@failure} class="px-1">
          {@error}
        </.failure>
        <p
          :if={@error && !@failure}
          id="composer-error"
          role="alert"
          class="flex items-start gap-1.5 px-1 text-meta font-semibold text-stuck-ink"
        >
          <.icon name="hero-exclamation-circle-micro" class="mt-0.5 size-4 shrink-0" />
          <span class="min-w-0 wrap-anywhere">{@error}</span>
        </p>
        <%!-- Where Return adds a line (app.js's data-phone-keys) the keys it
             names do not act, and the phone has no Stop turn here, so the
             line goes. --%>
        <p
          :if={@running}
          id="composer-running-hint"
          class="flex flex-wrap items-center gap-x-2 gap-y-1 px-1 text-caption text-graphite offline:hidden phone-keys:hidden"
        >
          <span class="hidden in-data-[armed=true]:inline">Enter sends it in a new thread.</span>
          <span class="in-data-[armed=true]:hidden">
            {if @harness && Ontic.Harness.steers(@harness),
              do: "Enter sends it for the agent's next step, ⌥↑ edits it before then.",
              else: "Enter queues for when this turn finishes, ⌥↑ edits queued."}
          </span>
          <.button
            id="composer-stop-inline"
            type="button"
            size="xs"
            intent={:tertiary}
            phx-click="stop"
            class="max-desk:hidden"
          >
            <.icon name="hero-stop-mini" class="size-3.5" /> Stop turn
          </.button>
        </p>
        <p
          :if={!@running && @hint}
          id="composer-hint"
          class="px-1 text-caption text-graphite max-desk:hidden offline:hidden phone-keys:hidden"
        >
          <span class="in-data-[armed=true]:hidden">Enter sends, Shift Enter adds a line.</span>
          <span class="hidden in-data-[armed=true]:inline">
            Enter sends in a new thread, Shift Enter adds a line.
          </span>
        </p>
      </form>
      <.button
        :if={@collapse_on_scroll}
        id="composer-reopen"
        type="button"
        aria-controls="composer-card"
        floating
        class="hidden rounded-full shadow-xs"
      >
        <.icon name="hero-pencil-square" class="size-4 text-icon" /> Message
      </.button>
      <form :if={@image_upload} id="composer-image-upload" phx-change="validate_images" hidden>
        <.live_file_input upload={@image_upload} />
        <.live_file_input :if={@file_upload} upload={@file_upload} />
      </form>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Composer">
        import {addToDraft, dropDraft, dropSent, flushDrafts, keepChips, keepDraft, readDraft, thisTab, typeDraft} from "@/js/stored_drafts.js"
        // As ThreadComponents.tight/1 draws a prompt.
        const tight = text => text.trim().replace(/\n(?:[ \t\r]*\n){2,}/g, "\n\n")
        // The draft lives here, never on the server: assets/js/stored_drafts.js
        // keeps it per thread with its message id, so a reload or a reconnect keeps
        // the text and a resend carries the same id. Typing starts nothing:
        // a session starts on the first send, so a draft never leaves a
        // session record behind.
        // The field's container is phx-update="ignore", which keeps only
        // data-* attributes current, so the placeholder follows the thread
        // from the form's data-placeholder. The field grows with its text
        // through #composer-grow's data-value, which app.css copies into a
        // hidden twin that sizes the grid row: each keystroke writes and
        // never reads layout (ontic.web.threads.req.typing_off_layout).
        //
        // A page outside a thread (the session page) hands a sent draft to
        // its thread: the server answers with composer:handoff once the
        // session is live and opens the thread, and the thread's composer
        // sends the draft on load as its own send, within HANDOFF ms. It
        // sends one frame after load, so the thread's opening scroll lands
        // before composer:sent pins their message. Any other page drops the
        // mark, so the draft only waits as a draft.
        const HANDOFF = 60000
        // How long after typing on Home New still takes the text along.
        const LEND = 300000
        // How long a message that another tab held for the connection still goes out by itself.
        const HELD = 5 * 60000
        const FOLD_BYTES = 32768
        // The page's uploads take this many each (ThreadLive's max_entries).
        const AT_ONCE = 20
        const CUT = "The connection dropped before the file was attached. Add it again once Ontic is back."
        const LOST = "The connection dropped, and the attached pictures are gone. Add them again once Ontic is back."
        const GONE = "Ontic could not take the file. Reload the page and add it again."
        const touch = () => matchMedia("(hover: none) and (pointer: coarse)").matches
        const phoneKeys = () => document.documentElement.hasAttribute("data-phone-keys")
        const newId = () => (crypto.randomUUID ? crypto.randomUUID() : "m-" + Date.now() + "-" + Math.random().toString(16).slice(2))

        export default {
          mounted() {
            this.input = this.el.querySelector("#composer-input")
            this.grower = this.el.querySelector("#composer-grow")
            this.input.addEventListener("composer:pause", () => {
              if (document.activeElement !== this.input) return
              const {selectionStart, selectionEnd, selectionDirection, scrollTop} = this.input
              this.edit = {selectionStart, selectionEnd, selectionDirection, scrollTop}
            })
            this.input.addEventListener("composer:resume", () => {
              if (!this.edit) return
              const {selectionStart, selectionEnd, selectionDirection, scrollTop} = this.edit
              this.edit = null
              this.input.focus({preventScroll: true})
              this.input.setSelectionRange(selectionStart, selectionEnd, selectionDirection)
              this.input.scrollTop = scrollTop
            })
            this.error = this.el.querySelector("#composer-error")?.textContent
            this.main = document.getElementById("main")
            this.js().ignoreAttributes(this.main, ["style"])
            const dock = this.el.closest("#composer-dock")
            const top = document.getElementById("thread-top")
            this.dockObserver = new ResizeObserver(entries => {
              for (const entry of entries) {
                const name = entry.target === dock ? "--o-dock-h" : "--o-thread-top-h"
                this.main.style.setProperty(name, entry.borderBoxSize[0].blockSize + "px")
              }
            })
            if (top) this.dockObserver.observe(top, {box: "border-box"})
            this.dockObserver.observe(dock, {box: "border-box"})
            let start
            const touchStart = e => {
              start = null
              if (!touch() || e.touches.length !== 1 || document.activeElement !== this.input ||
                  !document.getSelection()?.isCollapsed || this.input.selectionStart !== this.input.selectionEnd ||
                  e.target.closest("#composer-dock, pre, table, [data-state=open], [role=dialog], [role=menu]")) return
              for (let el = e.target; el && el !== this.main; el = el.parentElement) {
                if (el.scrollWidth > el.clientWidth) return
              }
              start = e.touches[0]
            }
            const touchMove = e => {
              if (e.touches.length !== 1) start = null
              if (!start) return
              const dx = e.touches[0].clientX - start.clientX
              const dy = e.touches[0].clientY - start.clientY
              if (dy >= 36 && dy > Math.abs(dx) * 1.6) {
                start = null
                this.input.blur()
              }
            }
            // They write until they press on the messages. A press on the rail
            // or the header takes them elsewhere, and Back returns the focus.
            this.input.addEventListener("focus", () => { this.writing = true })
            this.input.addEventListener("blur", flushDrafts)
            // Noted as it moves: a field that has left the page has no caret.
            this.input.addEventListener("scroll", () => { this.caret = {...this.caret, scrollTop: this.input.scrollTop} })
            this.noteCaret = () => {
              if (document.activeElement !== this.input) return
              const {selectionStart, selectionEnd, selectionDirection} = this.input
              this.caret = {...this.caret, selectionStart, selectionEnd, selectionDirection}
            }
            document.addEventListener("selectionchange", this.noteCaret)
            const press = e => { if (e.target.closest("#thread-cols")) this.writing = false }
            this.touchListeners = [["touchstart", touchStart], ["touchmove", touchMove], ["pointerdown", press]]
            for (const [event, listen] of this.touchListeners) {
              this.main.addEventListener(event, listen, {passive: true})
            }
            this.pending = new Map()
            this.entries = new MutationObserver(() => this.reconcile())
            const entries = document.getElementById("entries")
            if (entries) this.entries.observe(entries, {
              childList: true, subtree: true, attributeFilter: ["data-provisional"]
            })
            this.recovery = this.el.querySelector("#composer-recovery")
            this.el.querySelector("#composer-restore").addEventListener("click", () => {
              const at = this.input.selectionStart
              this.input.setRangeText(this.recoveries[0].text, at, at, "end")
              this.input.dispatchEvent(new Event("input", {bubbles: true}))
              // The copy it came from goes now.
              flushDrafts()
              this.input.focus({preventScroll: true})
              this.dismiss()
            })
            this.el.querySelector("#composer-dismiss").addEventListener("click", () => this.dismiss())
            this.sendButton = this.el.querySelector("#composer-send")
            this.sendButton.onpointerdown = e => e.preventDefault()
            this.el.querySelector("#composer-stop").addEventListener("click", e => {
              if (performance.now() < this.stopAfter) {
                e.preventDefault()
                e.stopImmediatePropagation()
              }
            })
            this.load()
            this.refused = this.el.querySelector("#composer-refused")
            this.refused.querySelector("button").addEventListener("click", () => this.refuse(null))
            this.bindImages(dock)
            // Snap and draw's annotated image and comment (Surfaces'
            // .Annotator) come in through the same path as a pasted image,
            // and Annotate page's (OnticWeb.PageSnap) with the chip that
            // says where it was taken.
            this.onAttach = e => {
              const {thread, files, text, chip} = e.detail || {}
              if (thread !== this.thread) return
              if (chip) this.pushEvent("chip-add", chip)
              if (files?.length) this.addImages(files)
              if (text) this.prefill(text, false)
            }
            window.addEventListener("ontic:attach", this.onAttach)
            this.onComposerAction = e => {
              const action = e.detail?.action
              if (action === "model") {
                const btn = document.querySelector("#composer-model-picker-button, #composer-model-picker button")
                btn?.click()
              } else if (action === "effort") {
                const btn = document.querySelector("#composer-effort-picker-button, #composer-effort-picker button")
                btn?.click()
              } else if (action === "permission") {
                const drawn = [...document.querySelectorAll("#permission-switch, #permission-switch-phone")]
                // On the desktop it stands in the header, on the phone in Session info.
                const button = drawn.find(button => button.offsetParent) || drawn[0]
                button?.click()
              }
            }
            window.addEventListener("ontic:composer-action", this.onComposerAction)
            this.stashNote = this.el.querySelector("#composer-stash-note")
            this.historyIdx = -1
            this.historyDraft = ""
            this.syncStashNote()
            this.input.addEventListener("input", () => {
              this.historyIdx = -1
              const field = this.input, pasted = field.value.length > this.grower.dataset.value.length + 1
              this.save({typing: true})
              this.grow()
              this.syncButtons()
              // Safari leaves the end of a long paste below the field's edge. Past the end is the end.
              if (pasted && field.selectionEnd === field.value.length) field.scrollTop = 1e6
            })
            this.input.addEventListener("keydown", e => {
              if (e.isComposing || e.keyCode === 229) return
              const mod = e.metaKey || e.ctrlKey
              const running = this.el.dataset.running === "true"
              // Option+Up while running pulls latest queued message back into composer.
              if (running && e.altKey && !mod && !e.shiftKey && e.key === "ArrowUp") {
                e.preventDefault()
                this.pushEvent("pull_latest_queued", {})
                return
              }
              // Prompt history recall with ArrowUp / ArrowDown when empty or cycling.
              const slashOpen = !!this.el.querySelector("#slash-menu[data-state=open]")
              if (!slashOpen && !mod && !e.altKey && !e.shiftKey && (e.key === "ArrowUp" || e.key === "ArrowDown")) {
                if (this.stepHistory(e.key === "ArrowUp" ? -1 : 1)) {
                  e.preventDefault()
                  return
                }
              }
              if (e.key === "Enter" && mod && e.altKey && !e.shiftKey && this.el.dataset.newThread) {
                e.preventDefault()
                this.pickNew()
                return
              }
              if (e.key !== "Enter" || e.altKey) return
              // Cmd+Shift+Enter while running stops the turn and sends the oldest queued message.
              if (running && mod && e.shiftKey) {
                e.preventDefault()
                this.pushEvent("send_oldest_queued", {})
                return
              }
              if (!mod && (e.shiftKey || phoneKeys())) return
              e.preventDefault()
              this.submit()
            })
            this.el.addEventListener("submit", e => { e.preventDefault(); this.submit() })
            this.el.addEventListener("composer:send", e => {
              const typeNext = !this.syncButtons().sendable
              if (e.detail?.new) this.pickNew()
              else {
                this.arm(false)
                this.send()
              }
              // The menu gives the focus back to its arrow first.
              if (typeNext || !touch()) setTimeout(() => this.input.focus({preventScroll: true}))
            })
            this.handleEvent("composer:sent", ({message_id}) => this.accept(message_id))
            this.handleEvent("composer:refused", ({message_id}) => {
              this.opened(message_id)
              this.finish(message_id, true)
            })
            this.handleEvent("composer:restore", ({thread, text}) => {
              if (!text) return
              if (thread === this.thread) this.recover({text, reason: "Cancelled"})
              else addToDraft({thread, text})
            })
            // The chips live on the server; this copy only brings them back
            // after a reload or a reconnect (chip-restore), so they survive
            // as their text does.
            this.handleEvent("composer:chips", keepChips)
            // A message menu's Ask in side chat (ontic:prefill on the field)
            // and Send to another agent's note (composer:prefill) put words
            // in the field for them to finish: the side chat's /btw leads
            // what they had typed, and a note follows it. A note for a thread
            // the page has not opened yet waits in that thread's draft.
            // Cmd+D (the .Keys hook) stashes text and chips, or pops the stash when empty.
            this.input.addEventListener("ontic:toggle-draft", () => this.toggleStash())
            this.input.addEventListener("ontic:prefill", e => this.prefill(e.detail.text, !e.detail.after))
            this.handleEvent("composer:prefill", ({thread, text}) => {
              if (thread === this.thread) return this.prefill(text, false)
              addToDraft({thread, text})
            })
            // Another tab sent or cleared the draft. When it began with the text that stands here,
            // that text goes here too. What was changed here is newer than what went, so it is
            // stored again, or the next load would take it for cleared.
            this.onStorage = e => {
              if (e.key !== this.key() || e.newValue !== null || readDraft(this.key())) return
              let gone = null
              try { gone = JSON.parse(e.oldValue) } catch (_e) {}
              const {id, text} = this.draft
              if (id === this.loaded || id === gone?.id || gone?.from?.includes(id)) {
                if (this.input.value === text) this.clear()
              } else if (text) {
                this.stored = null
                this.store()
              }
            }
            window.addEventListener("storage", this.onStorage)
            this.handleEvent("composer:handoff", ({message_id}) => {
              if (this.draft.id !== message_id) return
              this.draft.handoff = Date.now()
              this.save()
            })
            // The thread went on on another machine and the page opens it there. What was sent on
            // the way goes out from the new field, and what stands in this one goes along.
            this.handleEvent("composer:carry", ({to, sent}) => {
              const ids = sent.map(({message_id}) => message_id)
              const typed = ids.includes(this.draft.id) ? "" : this.input.value
              for (const id of ids) this.finish(id)
              this.dropRecoveries(({id}) => ids.includes(id))
              const key = "ontic:draft:" + to, text = sent.map(one => one.text).join("\n\n")
              if (text) keepDraft(key, {id: newId(), text, handoff: Date.now(), after: typed})
              else if (typed.trim()) keepDraft(key, {id: newId(), text: typed})
              else return
              this.clear()
            })
            // A message of a thread the page left went to its session after all.
            this.handleEvent("draft:sent", ({thread, message_id}) => {
              if (thread === this.thread) return this.accept(message_id)
              dropSent({thread, message_id})
            })
            this.take()
          },
          updated() {
            if (this.el.dataset.thread !== this.thread) {
              this.keepCaret()
              this.leave()
              this.reopenDock()
              this.save()
              this.load()
              this.take()
            }
            const error = this.el.querySelector("#composer-error")?.textContent
            this.syncButtons()
            if (error && error !== this.error) {
              this.inFlight = null
              if (this.pending.size === 1) this.finish(this.pending.keys().next().value, true)
            }
            this.error = error
          },
          reopenDock() { this.el.dispatchEvent(new CustomEvent("composer:reopen", {bubbles: true})) },
          // A message sent while the socket is down waits here and goes out
          // after the reconnect. One the server never answered waits too: its
          // id keeps a second try from sending it twice. What carries an
          // attachment returns to the composer, since the page holds those.
          disconnected() {
            this.offline = true
            this.opening = null
            for (const [id, {keeps}] of [...this.pending]) keeps ? this.hold(id) : this.finish(id, true)
            // The page that comes back knows nothing of a file that was on its way, or of a picture.
            if (this.el.querySelector("[data-draft-image]")) this.refuse(LOST)
            const slots = this.el.querySelectorAll("#composer-preparing li:has(progress)")
            if (slots.length || this.el.querySelector("[data-uploading-image], [data-uploading-file]")) this.refuse(CUT)
            slots.forEach(slot => slot.remove())
          },
          reconnected() {
            this.offline = false
            this.uploadCallbacks = new Set()
            const dock = this.el.closest("#composer-dock")
            const top = document.getElementById("thread-top")
            if (this.dockObserver && dock) {
              this.dockObserver.unobserve(dock)
              this.dockObserver.observe(dock, {box: "border-box"})
            }
            if (this.dockObserver && top) {
              this.dockObserver.unobserve(top)
              this.dockObserver.observe(top, {box: "border-box"})
            }
            this.syncButtons()
            this.restoreChips()
            this.askOpened()
            const pending = this.inFlight
            this.inFlight = null
            if (pending?.id === this.draft.id && pending.text === this.input.value) {
              this.pushEvent("send", pending.payload, () => {})
            }
            this.flush()
          },
          // Whether the thread takes files, asked when one comes: the page can learn it later.
          takesFiles() { return !!this.el.querySelector("#composer-image-picker") },
          refuse(why) {
            this.refused.hidden = !why
            this.refused.querySelector("[role=alert]").textContent = why || ""
            if (why) this.reopenDock()
          },
          bindImages(dock) {
            // A session's page has the field without a thread around it.
            const area = this.el.closest("#thread") || this.main
            // Live patches keep the hook when moving to a different thread.
            this.imageListeners = new AbortController()
            const options = {signal: this.imageListeners.signal}
            this.el.addEventListener("change", e => {
              if (e.target.id !== "composer-image-picker") return
              this.addImages([...e.target.files])
              e.target.value = ""
            }, options)
            this.input.addEventListener("paste", e => {
              const items = [...(e.clipboardData?.items || [])]
              const files = items.filter(item => item.kind === "file").map(item => item.getAsFile()).filter(Boolean)
              const text = e.clipboardData?.getData("text/plain") || ""
              // 32 KiB or more of pasted text rides as pasted.txt, never in
              // the field (ontic.web.threads.req.paste_fold).
              // With no connection it stays text, which is kept.
              if (this.el.dataset.files === "true" && !this.offline && !files.length && new TextEncoder().encode(text).length >= FOLD_BYTES) {
                e.preventDefault()
                this.addImages([new File([text], "pasted.txt", {type: "text/plain"})])
                return
              }
              // What a table copies is its text, with a picture of it beside.
              if (!files.length || (text && !this.takesFiles())) return
              if (!text) e.preventDefault()
              this.addImages(files)
            }, options)
            area.addEventListener("dragover", e => {
              if (!e.dataTransfer.types.includes("Files")) return
              e.preventDefault()
              // With no effect the browser sends no drop, and nobody could say why. "move"
              // draws no plus.
              const takes = this.takesFiles()
              e.dataTransfer.dropEffect = takes ? "copy" : "move"
              dock.dataset.dropActive = String(takes)
            }, options)
            area.addEventListener("dragleave", e => {
              if (!area.contains(e.relatedTarget)) dock.dataset.dropActive = "false"
            }, options)
            area.addEventListener("drop", e => {
              if (!e.dataTransfer.files.length) return
              e.preventDefault()
              dock.dataset.dropActive = "false"
              this.addImages([...e.dataTransfer.files])
            }, options)
          },
          preparing(file) {
            const slot = this.el.querySelector("#preparing-slot").content.firstElementChild.cloneNode(true)
            slot.querySelector("span").textContent = file.name
            const remove = slot.querySelector("button")
            remove.setAttribute("aria-label", "Remove " + file.name)
            remove.addEventListener("click", () => {
              slot.remove()
              this.syncButtons()
            })
            this.el.querySelector("#composer-preparing").append(slot)
            return slot
          },
          // LiveView drops an empty file without a word.
          refuseEmpty(slot) {
            slot.querySelector("progress").remove()
            const error = slot.querySelector("[role=status]")
            error.setAttribute("role", "alert")
            error.className = "text-caption text-stuck-ink"
            error.textContent = "Empty file"
            this.syncButtons()
          },
          // A picture goes as image input, prepared here. Any other file, and
          // a picture that cannot be prepared, attaches as it is.
          async addImages(files) {
            if (!this.takesFiles()) return this.refuse(this.el.dataset.noFiles || GONE)
            if (this.offline) return this.refuse(CUT)
            // One more than the page takes at a time would wait for good, with Send off.
            const busy = this.el.querySelectorAll("#composer-preparing progress, [data-uploading-image], [data-uploading-file]").length
            const rest = files.slice(Math.max(0, AT_ONCE - busy)).length
            files = files.slice(0, files.length - rest)
            this.refuse(rest ? AT_ONCE + " files attach at a time. " + rest + " did not. Add " + (rest === 1 ? "it" : "them") + " again." : null)
            const isImage = f => f.type.startsWith("image/") || /\.(heic|heif|svg)$/i.test(f.name)
            const documents = files.filter(f => !isImage(f))
            if (documents.length) this.uploadFiles(documents)
            files = files.filter(isImage)
            if (!files.length) return
            const thread = this.thread
            const slots = files.map(file => this.preparing(file))
            this.syncButtons()
            const prepared = new Map(), originals = new Map()
            for (const [i, file] of files.entries()) {
              const slot = slots[i]
              if (!slot.isConnected) continue
              const image = await this.prepareImage(file).catch(() => null)
              if (slot.isConnected) image ? prepared.set(slot, image) : originals.set(slot, file)
            }
            if (!this.el.isConnected || thread !== this.thread) return
            this.startUpload("images", prepared)
            if (originals.size) this.uploadFiles([...originals.values()], [...originals.keys()])
          },
          prepareUpload() {
            const ready = () => {
              if (this.uploadCallbacks.delete(ready)) this.syncButtons()
            }
            this.uploadCallbacks.add(ready)
            this.syncButtons()
            return ready
          },
          // Bridge the gap between handing files to LiveView and the first progress patch.
          startUpload(name, pending) {
            const slots = [...pending.keys()].filter(slot => slot.isConnected)
            if (!slots.length) return
            const input = document.querySelector('#composer-image-upload input[name="' + name + '"]')
            if (!input) {
              slots.forEach(slot => slot.remove())
              this.syncButtons()
              return this.refuse(this.el.dataset.noFiles || GONE)
            }
            const ready = this.prepareUpload()
            const cancel = name === "images" ? "cancel_image" : "cancel_file"
            const cancelled = new Set()
            for (const slot of slots) {
              slot.querySelector("button").addEventListener("click", () => {
                const ref = pending.get(slot)._phxRef
                cancelled.add(ref)
                this.pushEvent(cancel, {ref})
              })
            }
            input.addEventListener("phx:live-file:updated", () => {
              // Validation can echo a removed file before Cancel lands. Keep it
              // out of auto-upload preflight, which would register it again.
              if (cancelled.size) {
                const refs = input.dataset.phxActiveRefs.split(",")
                input.dataset.phxActiveRefs = refs.filter(ref => !cancelled.has(ref)).join(",")
                for (const ref of cancelled) {
                  const row = this.el.querySelector('[phx-click="' + cancel + '"][phx-value-ref="' + ref + '"]')
                  if (row) row.closest("li").hidden = true
                }
              }
              slots.forEach(slot => slot.remove())
              ready()
            }, {once: true})
            this.upload(name, slots.map(slot => pending.get(slot)))
          },
          uploadFiles(files, slots = files.map(file => this.preparing(file))) {
            const pending = new Map()
            slots.forEach((slot, i) => files[i].size ? pending.set(slot, files[i]) : this.refuseEmpty(slot))
            if (!pending.size) return
            const ready = this.prepareUpload()
            const thread = this.thread
            // LiveView holds the files' field back while a picture beside it is on its way.
            const start = tries => {
              const here = this.el.isConnected && thread === this.thread
              if (here && tries && !document.querySelector('#composer-image-upload input[name="files"]')) {
                return setTimeout(start, 100, tries - 1)
              }
              if (here) this.startUpload("files", pending)
              ready()
            }
            this.pushEvent("allow_files", {}, () => start(50))
          },
          // The picture as image input, or null when it is empty or over the budget.
          async prepareImage(file) {
            const budget = Number(this.el.dataset.imageBudget)
            if (file.type === "image/svg+xml" || /\.svg$/i.test(file.name)) {
              return !file.size || file.size > budget ? null : file
            }
            let source, url
            try {
              try { source = await createImageBitmap(file, {imageOrientation: "from-image"}) }
              catch (_error) {
                url = URL.createObjectURL(file)
                source = new Image()
                source.src = url
                await source.decode()
              }
              const gif = file.type === "image/gif"
              // Drawing a GIF smaller would keep only its first frame.
              if (gif && (file.size > budget || Math.max(source.width, source.height) > 8192)) return null
              const thumb = await this.resizeImage(source, 512, "image/jpeg", 0.82)
              let mime = file.type === "image/png" ? "image/png" : "image/jpeg"
              let full = gif ? file : await this.resizeImage(source, 4096, mime, 0.9)
              let name = file.name || "Pasted image"
              if (!gif && full.size > budget) {
                mime = "image/jpeg"
                full = await this.resizeImage(source, 3072, mime, 0.8)
              }
              if (full.size > budget) return null
              if (!gif) name = name.replace(/\.[^.]+$/, "") + (mime === "image/png" ? ".png" : ".jpg")
              const header = new Uint8Array(12)
              header.set(new TextEncoder().encode("ONTICIMG"))
              new DataView(header.buffer).setUint32(8, thumb.size)
              return new File([header, thumb, full], name, {type: full.type})
            } finally {
              source?.close?.()
              if (url) URL.revokeObjectURL(url)
            }
          },
          resizeImage(image, edge, mime, quality) {
            const scale = Math.min(1, edge / Math.max(image.width, image.height))
            const canvas = document.createElement("canvas")
            canvas.width = Math.max(1, Math.round(image.width * scale))
            canvas.height = Math.max(1, Math.round(image.height * scale))
            const ctx = canvas.getContext("2d")
            if (mime === "image/jpeg") {
              ctx.fillStyle = "white"
              ctx.fillRect(0, 0, canvas.width, canvas.height)
            }
            ctx.drawImage(image, 0, 0, canvas.width, canvas.height)
            return new Promise((resolve, reject) => canvas.toBlob(blob => blob ? resolve(blob) : reject(), mime, quality))
          },
          prefill(text, lead, focus = true) {
            this.reopenDock()
            const now = this.input.value
            this.input.value = !now ? text : lead ? text + now : now + "\n\n" + text
            this.save()
            this.grow()
            this.syncButtons()
            if (!focus) return
            this.input.focus({preventScroll: true})
            const end = lead ? text.length : this.input.value.length
            this.input.setSelectionRange(end, end)
          },
          payload(text, message_id) {
            return {text, message_id}
          },
          key() { return "ontic:draft:" + this.thread },
          historyKey() { return "ontic:history:" + this.thread },
          stashKey() { return "ontic:stash:" + this.thread },
          chipsKey() { return "ontic:chips:" + this.thread },
          loadHistory() {
            try {
              const list = JSON.parse(localStorage.getItem(this.historyKey()) || "[]")
              return Array.isArray(list) ? list : []
            } catch (_e) { return [] }
          },
          recordHistory(text) {
            const clean = text.trim()
            if (!clean) return
            const list = this.loadHistory()
            if (list[list.length - 1] === clean) return
            list.push(clean)
            if (list.length > 50) list.splice(0, list.length - 50)
            try { localStorage.setItem(this.historyKey(), JSON.stringify(list)) } catch (_e) {}
          },
          stepHistory(dir) {
            const list = this.loadHistory()
            if (!list.length) return false
            if (dir < 0) {
              if (this.historyIdx === -1) {
                if (this.input.value.trim() !== "") return false
                this.historyDraft = this.input.value
                this.historyIdx = list.length - 1
              } else if (this.historyIdx > 0) {
                this.historyIdx -= 1
              }
            } else {
              if (this.historyIdx === -1) return false
              if (this.historyIdx < list.length - 1) {
                this.historyIdx += 1
              } else {
                this.historyIdx = -1
                this.input.value = this.historyDraft
                this.save()
                this.grow()
                this.syncButtons()
                return true
              }
            }
            this.input.value = list[this.historyIdx] || ""
            this.save()
            this.grow()
            this.syncButtons()
            const end = this.input.value.length
            this.input.setSelectionRange(end, end)
            return true
          },
          syncStashNote() {
            if (!this.stashNote) return
            this.stashNote.hidden = !readDraft(this.stashKey())
          },
          toggleStash() {
            const text = this.input.value
            if (text.trim() !== "") {
              const chips = readDraft(this.chipsKey()) || []
              // With no room for the stash the text stays in the field.
              if (!keepDraft(this.stashKey(), {text, chips})) return
              this.clear()
              this.syncStashNote()
              return
            }
            const stashed = readDraft(this.stashKey())
            if (!stashed || typeof stashed.text !== "string") return
            dropDraft(this.stashKey())
            this.input.value = stashed.text
            this.save()
            this.grow()
            this.syncButtons()
            if (Array.isArray(stashed.chips) && stashed.chips.length && this.el.dataset.chips === "true") {
              this.pushEvent("chip-restore", {chips: stashed.chips})
            }
            const end = this.input.value.length
            this.input.setSelectionRange(end, end)
            this.syncStashNote()
          },
          load() {
            // Stop waits 0.6 s when it takes the place of Send, so a double tap
            // on Send stops nothing. In a thread just opened, a tap means Stop.
            if (!this.inFlight) this.showingStop = undefined
            this.stopAfter = 0
            this.inFlight = null
            this.opening = null
            this.armed = false
            this.thread = this.el.dataset.thread
            this.edit = null
            this.historyIdx = -1
            this.historyDraft = ""
            this.el.querySelector("#composer-preparing")?.replaceChildren()
            this.uploadCallbacks = new Set()
            this.recoveries = []
            this.heldIds = new Set()
            try {
              const saved = JSON.parse(sessionStorage.getItem(this.key() + ":restore"))
              if (Array.isArray(saved)) this.recoveries = saved.filter(item => item?.text && !this.delivered(item.id))
            } catch (_e) {}
            // Before anything below stores what this page holds.
            this.loadHeld()
            this.showRecovery()
            const saved = readDraft(this.key())
            this.draft = saved?.id ? saved : {text: "", id: newId()}
            this.loaded = saved?.id
            this.stored = JSON.stringify(this.draft)
            this.bring()
            // What they typed before the page was connected (assets/js/lost_tap.js) goes on
            // under a draft that waited here.
            const early = this.input.typedEarly && this.input.value.trim() ? this.input.value : ""
            delete this.input.typedEarly
            if (early) {
              const {submitted, id, text, prior} = this.draft
              const waited = submitted || this.delivered(id) ? "" : text
              // A message that was sent before the page loaded again and that no entry shows
              // gives way to what they type, and waits beside it like any that did not arrive.
              if (submitted && text && !this.arrived(this.draft) && !this.recoveries.some(item => item.id === id)) {
                this.recoveries.push({id, text, prior, reason: "Not sent", draft: true})
                this.showRecovery()
              }
              this.draft = {id: newId(), text: waited ? waited + "\n" + early : early}
            }
            if (!early || this.input.value !== this.draft.text) this.input.value = this.draft.text || ""
            if (early) this.save()
            this.reconcileDraft()
            this.grow()
            if (!early) this.placeCaret()
            this.syncButtons()
            this.restoreChips()
            this.askOpened()
            this.syncStashNote()
          },
          keepCaret() {
            const caret = JSON.stringify({...this.caret, writing: this.writing})
            try { sessionStorage.setItem("ontic:caret:" + this.thread, caret) } catch (_e) {}
            this.writing = document.activeElement === this.input
          },
          placeCaret() {
            let at = null
            try { at = JSON.parse(sessionStorage.getItem("ontic:caret:" + this.thread)) } catch (_e) {}
            this.caret = at
            if (!at) return
            if (this.input.value && at.selectionEnd != null) {
              this.input.setSelectionRange(at.selectionStart, at.selectionEnd, at.selectionDirection)
            }
            if (at.writing && !document.activeElement?.closest("input, textarea, [contenteditable], dialog, [role=dialog]")) {
              this.input.focus({preventScroll: true})
            }
            if (at.scrollTop) this.input.scrollTop = at.scrollTop
          },
          // Text typed in a new thread they left again belongs to the thread
          // New opens next, and leaves the field it was typed in.
          bring() {
            const last = "ontic:last-composer", picked = "ontic:new-remote", now = Date.now()
            try {
              const from = JSON.parse(sessionStorage.getItem(last) || "null")
              const fresh = this.el.dataset.new === "true" ||
                (this.thread.startsWith("peer:") && now - Number(sessionStorage.getItem(picked)) < 30000)
              sessionStorage.removeItem(picked)
              this.lends = fresh
              sessionStorage.setItem(last, JSON.stringify({thread: this.thread, lends: this.lends, at: now}))
              if (!fresh || this.draft.text || !from?.lends || from.thread === this.thread || now - from.at > LEND) return
              const key = "ontic:draft:" + from.thread
              const typed = readDraft(key)
              if (!typed?.text || typed.submitted) return
              this.draft.text = typed.text
              this.store()
              dropDraft(key)
            } catch (_e) {}
          },
          restoreChips() {
            if (this.el.dataset.chips !== "true" || this.el.querySelector("[data-chip]")) return
            const chips = readDraft(this.chipsKey())
            if (Array.isArray(chips) && chips.length) this.pushEvent("chip-restore", {chips})
          },
          save({submitted = false, typing = false} = {}) {
            const text = this.input.value
            // An id belongs to one text, so two tabs that change one draft send two messages.
            // An answer to a submitted draft can still arrive after an edit.
            if (text !== this.draft.text) {
              if (this.draft.submitted) {
                this.draft = {id: newId(), text}
                this.inFlight = null
              } else {
                // The versions it was loaded as, by which another tab knows its own text in it.
                if (this.draft.id === this.loaded) this.draft.from = [...(this.draft.from || []), this.loaded].slice(-20)
                this.draft.id = newId()
                this.draft.text = text
                delete this.draft.opening
              }
            }
            if (submitted) this.draft.submitted = true
            if (this.lends) {
              try { sessionStorage.setItem("ontic:last-composer", JSON.stringify({thread: this.thread, lends: true, at: Date.now()})) } catch (_e) {}
            }
            this.store(typing)
          },
          // Only what changed here is written, so leaving a thread brings nothing back that
          // another tab sent meanwhile.
          store(typing = false) {
            const draft = JSON.stringify(this.draft)
            if (draft === this.stored) return
            this.stored = draft
            if (this.draft.text) (typing ? typeDraft : keepDraft)(this.key(), this.draft)
            else dropDraft(this.key())
          },
          take() {
            const {handoff: at, after} = this.draft
            if (!at) return
            delete this.draft.handoff
            delete this.draft.after
            this.save()
            if (this.el.dataset.inThread !== "true" || Date.now() - at >= HANDOFF) return
            const thread = this.thread
            cancelAnimationFrame(this.taking)
            this.taking = requestAnimationFrame(() => {
              if (this.thread !== thread) return
              this.send()
              // What they typed behind it waits in the field.
              if (after?.trim()) this.prefill([this.input.value, after].filter(Boolean).join("\n\n"), false, false)
            })
          },
          destroyed() {
            this.entries.disconnect()
            document.removeEventListener("selectionchange", this.noteCaret)
            window.removeEventListener("storage", this.onStorage)
            this.keepCaret()
            this.leave()
            this.imageListeners?.abort()
            window.removeEventListener("ontic:attach", this.onAttach)
            window.removeEventListener("ontic:composer-action", this.onComposerAction)
            cancelAnimationFrame(this.taking)
            this.dockObserver.disconnect()
            this.main.style.removeProperty("--o-dock-h")
            this.main.style.removeProperty("--o-thread-top-h")
            this.js().ignoreAttributes(this.main, [])
            for (const [event, listen] of this.touchListeners) this.main.removeEventListener(event, listen)
          },
          clear() {
            this.inFlight = null
            this.historyIdx = -1
            this.historyDraft = ""
            this.input.value = ""
            this.draft = {text: "", id: newId()}
            this.el.querySelector("#slash-menu")?.dispatchEvent(new Event("combobox:close"))
            this.store()
            this.grow()
            this.syncButtons()
          },
          grow() { this.grower.dataset.value = this.input.value },
          syncButtons() {
            const attached = !!this.el.querySelector("[data-draft-image], [data-chip]")
            this.preparingImages = this.el.querySelectorAll("#composer-preparing progress").length
            const uploading = this.preparingImages > 0 || this.uploadCallbacks.size > 0 ||
              !!this.el.querySelector("[data-uploading-image], [data-uploading-file]")
            const sendable = !!this.input.value.trim() || attached
            const stop = this.el.dataset.running === "true" && !sendable && !uploading
            if (stop && this.showingStop === false) this.stopAfter = performance.now() + 600
            this.showingStop = stop
            this.el.dataset.sendable = String(sendable)
            this.el.dataset.uploading = String(uploading)
            this.sendButton.disabled = uploading
            this.syncArmed()
            return {attached, uploading, sendable}
          },
          // Armed, the next message goes to a new thread. Only this page knows it, so each
          // patch of the server takes these marks off and updated() puts them back.
          syncArmed() {
            const armed = this.goesNew()
            this.el.dataset.armed = String(armed)
            const label = armed ? "Send in a new thread" : "Send"
            this.sendButton.setAttribute("aria-label", label)
            this.sendButton.title = label
            const icon = this.sendButton.firstElementChild
            icon.classList.toggle("hero-arrow-up-mini", !armed)
            icon.classList.toggle("hero-arrow-turn-down-right-mini", armed)
            this.el.querySelector("#composer-send-here")?.setAttribute("aria-checked", String(!armed))
            this.el.querySelector("#composer-send-new")?.setAttribute("aria-checked", String(armed))
            // Stop stands in place of Send while a turn runs, so the empty field says it too.
            const words = armed ? "Message in a new thread" : this.el.dataset.placeholder
            if (this.input.placeholder === words) return
            this.input.placeholder = words
            this.input.setAttribute("aria-label", words)
          },
          goesNew() { return this.armed && this.el.dataset.newThread === "true" },
          arm(armed) {
            this.armed = armed
            this.syncArmed()
          },
          submit() { this.goesNew() ? this.sendNew() : this.send() },
          // With nothing to send yet, the choice waits for what they type.
          pickNew() { this.syncButtons().sendable ? this.sendNew() : this.arm(true) },
          recover(item) {
            const {attached, uploading} = this.syncButtons()
            if (!this.input.value && !attached && !uploading && !this.inFlight && !this.pending.size) {
              if (item.id) this.draft = {id: item.id, text: item.text, submitted: true, prior: item.prior}
              this.prefill(item.text, false, false)
              this.reconcileDraft()
            } else {
              this.recoveries.push(item)
              this.showRecovery()
              this.reopenDock()
            }
          },
          dismiss() {
            this.recoveries.shift()
            this.showRecovery()
          },
          showRecovery() {
            this.recovery.hidden = !this.recoveries.length
            this.recovery.querySelector("[role=status]").textContent = this.recoveries[0]?.reason || ""
            // Attachments stay in the composer, so without text there is nothing to put back.
            this.recovery.querySelector("#composer-restore").hidden = !this.recoveries[0]?.text?.trim()
            this.storeRecovery()
          },
          // A reload before acknowledgment must leave a copy behind in this tab.
          storeRecovery() {
            // An old held one that is offered stays where a restart finds it.
            const all = this.recoveries.concat(Array.from(this.pending.values(), p => p.item))
            const held = all.filter(item => item.held)
            const items = all.filter(item => !item.held)
            try {
              if (items.length) sessionStorage.setItem(this.key() + ":restore", JSON.stringify(items))
              else sessionStorage.removeItem(this.key() + ":restore")
            } catch (_e) {}
            this.storeHeld(held)
          },
          // Another tab may hold messages of this thread too, so only the ones this page
          // holds or held change.
          storeHeld(held) {
            const ids = new Set(held.map(item => item.id))
            const mine = new Set([...this.heldIds, ...ids])
            if (!mine.size) return
            this.heldIds = ids
            const others = this.storedHeld().filter(item => !mine.has(item?.id))
            const all = others.concat(held)
            if (all.length) keepDraft(this.key() + ":held", all)
            else dropDraft(this.key() + ":held")
          },
          storedHeld() {
            const held = readDraft(this.key() + ":held")
            return Array.isArray(held) ? held : []
          },
          accept(id) {
            // The new thread has its message, so the next one goes here again.
            if (this.sentNew === id) this.arm(false)
            if (this.draft.id === id) this.clear()
            this.finish(id)
            this.opened(id)
            this.dropRecoveries(item => item.id === id)
          },
          dropRecoveries(matches) {
            const remaining = this.recoveries.filter(item => !matches(item))
            if (remaining.length === this.recoveries.length) return
            this.recoveries = remaining
            this.showRecovery()
          },
          messageEntry(id) {
            return id && (document.getElementById("entry-you-" + id) || document.getElementById("entry-you-s-" + id))
          },
          delivered(id) {
            const entry = this.messageEntry(id)
            return entry && !entry.hasAttribute("data-provisional")
          },
          confirmedOwners(text) {
            const ids = []
            const owner = "#entries > :not([data-provisional]) > [data-entry=you]"
            for (const body of document.querySelectorAll(owner + " :is(p[data-bubble], [data-brief] > p)")) {
              if (tight(body.textContent) === tight(text)) ids.push(body.closest("#entries > *").id)
            }
            return ids
          },
          reconcileDraft() {
            // One that was never submitted here went out from another tab.
            const {text} = this.draft
            if (text && this.input.value === text && this.arrived(this.draft)) this.clear()
          },
          // A harness can replace the id. Ignore identical prompts already present at send.
          arrived({id, text, prior}) {
            return this.delivered(id) || (prior && this.confirmedOwners(text).some(key => !prior.includes(key)))
          },
          reconcile() {
            this.reconcileDraft()
            for (const [id, pending] of this.pending) {
              const entry = this.messageEntry(id)
              // A peer echo replaces the bubble but can still be refused.
              if (entry?.hasAttribute("data-provisional")) pending.bubble.remove()
              else if (entry) this.finish(id)
            }
            this.dropRecoveries(item => item.draft ? this.arrived(item) : this.delivered(item.id))
          },
          leave() {
            flushDrafts()
            this.refuse(null)
            for (const [id, {item}] of [...this.pending]) {
              if (this.offline && item.held) continue
              delete item.held
              this.recoveries.push(item)
              this.finish(id)
            }
            this.showRecovery()
          },
          finish(id, failed = false) {
            const pending = this.pending.get(id)
            if (!pending) return
            clearTimeout(pending.timer)
            pending.bubble.remove()
            this.pending.delete(id)
            delete pending.item.held
            if (failed) this.recover(pending.item)
            this.storeRecovery()
          },
          collectAttachmentPreviews() {
            const previews = []
            for (const li of this.el.querySelectorAll("[data-draft-image]")) {
              const name = li.querySelector("[data-words] [data-image-name]")?.textContent?.trim() || "Image"
              const img = li.querySelector("img")
              previews.push({kind: "image", label: name, src: img?.getAttribute("src") || null})
            }
            for (const chip of this.el.querySelectorAll("[data-chip]")) {
              const label = chip.textContent?.trim() || "Attachment"
              previews.push({kind: "chip", label})
            }
            return previews
          },
          send() {
            const {attached, sendable} = this.syncButtons()
            const slot = document.getElementById("thread-pending")
            const command = /^\/(btw|decide|remember)(?:\s|$)/.test(this.input.value.trim())
            if (this.sendButton.disabled || !sendable || this.opening) return
            if (this.offline && (attached || command || !slot)) return
            this.refuse(null)
            this.save({submitted: true})
            const {text, id: message_id} = this.draft
            const trimmed = text.trim()
            const payload = this.payload(text, message_id)
            const isBtw = /^\/btw(?:\s|$)/.test(trimmed)
            const isDecide = /^\/decide(?:\s|$)/.test(trimmed)
            const isRemember = /^\/remember(?:\s|$)/.test(trimmed)
            const localCommand = isBtw || isDecide || isRemember
            const coldStart = this.el.dataset.session === "false" && !localCommand
            this.recordHistory(text)
            if (slot) {
              const bubble = this.pendingBubble(text)
              const attSlot = bubble.querySelector("[data-pending-attachments]")
              if (attached && attSlot) {
                const previews = this.collectAttachmentPreviews()
                if (previews.length) {
                  attSlot.classList.remove("hidden")
                  attSlot.classList.add("flex")
                  for (const item of previews) {
                    const tag = document.createElement("span")
                    tag.className = "inline-flex max-w-full items-center gap-1.5 rounded-md border border-edge bg-raised px-2 py-1 text-caption text-ink"
                    if (item.src) {
                      const img = document.createElement("img")
                      img.src = item.src
                      img.alt = ""
                      img.className = "size-5 rounded-sm object-cover"
                      tag.append(img)
                    }
                    const label = document.createElement("span")
                    label.className = "truncate"
                    label.textContent = item.label
                    tag.append(label)
                    attSlot.append(tag)
                  }
                }
              }
              const note = bubble.querySelector("[data-pending-note]")
              if (note) {
                const label = isBtw
                  ? "Asking on the side…"
                  : isDecide
                    ? "Saving decision…"
                    : isRemember
                      ? "Remembering…"
                      : coldStart
                        ? "Starting session…"
                        : ""
                if (label) {
                  note.textContent = label
                  note.hidden = false
                }
              }
              slot.append(bubble)
              // A command waits for its answer, which a linked machine gives within 45 seconds.
              // Without one its words come back.
              const timer = setTimeout(() => this.finish(message_id, true), localCommand ? 60000 : 8000)
              const item = {id: message_id, text, prior: this.confirmedOwners(text), reason: "Not sent"}
              this.pending.set(message_id, {bubble, timer, item, payload, keeps: !attached && !localCommand})
              this.storeRecovery()
              this.clear()
            } else {
              this.inFlight = {id: message_id, text, payload}
            }
            this.main.dispatchEvent(new CustomEvent("thread:send", {detail: {message_id}}))
            const cost = this.el.querySelector("#composer-fast-cost")
            if (cost) this.js().hide(cost)
            if (this.offline) this.hold(message_id)
            else this.push(message_id, payload)
          },
          // The first message of a new thread. It stays in the field until that thread is there,
          // and its id finds the thread again, so nothing opens two.
          sendNew() {
            const {sendable} = this.syncButtons()
            if (this.sendButton.disabled || !sendable || this.opening) return
            if (this.offline) return this.refuse("No connection. Your message is still here. Send it again once Ontic is back.")
            this.refuse(null)
            this.save()
            this.draft.opening = true
            this.store()
            const {text, id} = this.draft
            this.recordHistory(text)
            this.open("send_new", {text, message_id: id})
          },
          open(event, payload) {
            const id = this.opening = this.sentNew = payload.message_id
            this.pushEvent(event, payload, reply => { if (!reply?.wait) this.opened(id) })
          },
          // A linked machine takes as long as its files do, and answers with draft:sent or
          // composer:refused.
          opened(id) {
            if (this.opening === id) this.opening = null
            if (this.draft.id !== id) return
            delete this.draft.opening
            this.store()
          },
          // The answer to one of those was lost with the connection or the page.
          askOpened() {
            if (this.draft.opening) this.open("sent_new", {message_id: this.draft.id})
          },
          push(message_id, payload) {
            // The same refusal can be returned again without a DOM patch.
            this.pushEvent("send", payload, () => {
              if (!this.el.querySelector("#composer-error")) return
              if (this.inFlight?.id === message_id) this.inFlight = null
              this.finish(message_id, true)
            })
          },
          hold(id) {
            const {bubble, item, payload, timer} = this.pending.get(id)
            clearTimeout(timer)
            item.held = payload
            item.at ||= Date.now()
            item.tab ||= thisTab()
            const note = bubble.querySelector("[data-pending-note]")
            note.textContent = "Sends when the connection is back"
            note.hidden = false
            this.storeRecovery()
          },
          flush() {
            for (const [id, pending] of this.pending) {
              if (!pending.item.held) continue
              pending.timer = setTimeout(() => this.finish(id, true), 8000)
              this.push(id, {...pending.item.held, again: true})
            }
          },
          // What waited when the page was closed or loaded again.
          loadHeld() {
            const slot = document.getElementById("thread-pending")
            if (!slot) return
            for (const item of this.storedHeld()) {
              if (!item?.held || this.pending.has(item.id)) continue
              // One the thread has already leaves the store below.
              this.heldIds.add(item.id)
              if (this.delivered(item.id)) continue
              // One from before the app started again may have arrived, so they decide.
              if (item.tab !== thisTab() && !(Date.now() - item.at <= HELD)) {
                this.recoveries.push(item)
                continue
              }
              const bubble = this.pendingBubble(item.text)
              slot.append(bubble)
              this.pending.set(item.id, {bubble, item, payload: item.held, keeps: true})
              this.hold(item.id)
            }
            this.storeRecovery()
            if (!this.offline) this.flush()
          },
          pendingBubble(text) {
            const bubble = this.el.querySelector("#composer-pending").content.firstElementChild.cloneNode(true)
            const p = bubble.querySelector("p[data-bubble]")
            if (text.trim()) p.textContent = tight(text)
            else p.hidden = true
            return bubble
          },
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ComposerDock">
        // Scroll measurements stay here so the draft hook can grow the field
        // without reading layout.
        const phone = () => matchMedia("(width < 47.5625rem)").matches
        const DOCK_PAUSE = 250

        export default {
          mounted() {
            this.main = document.getElementById("main")
            this.form = this.el.querySelector("#composer")
            this.input = this.form.querySelector("#composer-input")
            this.resetScroll()
            this.dockUntil = 0
            this.listeners = new AbortController()
            const signal = this.listeners.signal
            this.js().ignoreAttributes(this.el, ["data-collapsed"])
            this.main.addEventListener("thread:scroll", e => this.scrollDock(e.detail.readerDown), {signal})
            window.addEventListener("resize", () => {
              if (!phone()) this.collapse(false)
            }, {signal})
            window.addEventListener("ontic:layers", () => this.reopenIfBusy(), {signal})
            // Unfold before the message menu runs its focus command.
            document.addEventListener("click", e => {
              if (e.target.closest?.("#msg-ctx-quote"))
                this.input.dispatchEvent(new CustomEvent("composer:reopen", {bubbles: true}))
            }, {capture: true, signal})
            this.el.addEventListener("composer:reopen", () => {
              this.collapse(false)
              this.resetScroll()
            }, {signal})
            this.el.querySelector("#composer-reopen").addEventListener("click", () => {
              this.collapse(false)
              // Safari only opens the keyboard if focus happens in this tap.
              this.input.focus({preventScroll: true})
            }, {signal})
          },
          updated() { this.reopenIfBusy() },
          reconnected() {
            this.collapse(false)
            this.resetScroll()
          },
          destroyed() {
            clearTimeout(this.dockRestore)
            this.listeners.abort()
          },
          reopenIfBusy() {
            if (this.el.hasAttribute("data-collapsed") && this.busy()) this.collapse(false)
          },
          busy() {
            return document.activeElement === this.input || this.input.value.length > 0 ||
              this.form.querySelector("#composer-recovery:not([hidden]), #composer-images, #composer-chips, #composer-error, #composer-refusal, [role=alert]:not([hidden]):not([hidden] *), [data-state=open], [aria-expanded=true]") ||
              document.querySelector("#session-info, #composer-quota-sheet[data-state=open], #composer-model-sheet, #composer-effort-sheet, #turn-index[data-state=open]")
          },
          resetScroll() {
            this.lastTop = this.scrollFloor = Math.max(0, this.main.scrollTop)
          },
          collapse(collapsed) {
            if (this.el.hasAttribute("data-collapsed") === collapsed) return
            clearTimeout(this.dockRestore)
            this.el.toggleAttribute("data-collapsed", collapsed)
            this.dockUntil = performance.now() + DOCK_PAUSE
            this.resetScroll()
          },
          scrollDock(readerDown = false) {
            if (!phone()) return
            const {scrollTop: top, clientHeight, scrollHeight} = this.main
            const movingDown = top > this.lastTop
            this.lastTop = top
            if (top < 0 || top + clientHeight >= scrollHeight - 2) {
              this.resetScroll()
              return
            }
            const remaining = this.dockUntil - performance.now()
            if (this.el.hasAttribute("data-collapsed")) {
              if (top <= 16 && document.querySelector("#thread-body[data-top=true]")) {
                clearTimeout(this.dockRestore)
                if (remaining > 0) this.dockRestore = setTimeout(() => this.scrollDock(), remaining)
                else this.collapse(false)
              }
              return
            }
            if (!readerDown || !movingDown || remaining > 0 || this.busy()) {
              this.scrollFloor = top
              return
            }
            if (top > 48 && top - this.scrollFloor > 12) this.collapse(true)
          },
        }
      </script>
    </div>
    """
  end

  # When a waiting message is read. A command needs a turn of its own.
  defp reads(entry, next_step?) do
    if next_step? and Ontic.Commands.route(entry.text, nil) == :prompt,
      do: "Read at the agent's next step",
      else: "Read after this turn"
  end

  defp image_size(bytes) when bytes < 1_000, do: "#{bytes} B"
  defp image_size(bytes) when bytes < 1_000_000, do: "#{Float.round(bytes / 1_000, 1)} KB"
  defp image_size(bytes), do: "#{Float.round(bytes / 1_000_000, 1)} MB"

  defp image_upload_error(:too_many_files), do: "Add up to 20 images at a time."
  defp image_upload_error(error), do: Ontic.Attachments.message(error)

  # Only a helper's message opens a thread on this socket, its own at
  # /chat/<id>; any other sender's opens its session record.
  defp sender_link(%{via: "helpers.answer", session_id: id}),
    do: [patch: Ontic.Helpers.thread_path(id)]

  defp sender_link(%{instance: instance, session_id: id}) when is_binary(instance),
    do: [navigate: remote_session_path(instance, id)]

  defp sender_link(%{session_id: id}), do: [navigate: ~p"/sessions/#{id}"]

  attr :call, :map, required: true
  attr :instance, :string, required: true, doc: "nil for one that a link may not name"

  defp remote_sent(assigns) do
    ~H"""
    <.icon name={remote_icon(@call.recipient_state)} class="o-row-glyph size-4 shrink-0 text-icon" />
    <span class="min-w-0 flex-1 break-words py-1">
      {@call.verb}
      <span class="inline-flex align-middle">
        <.agent_mark mark={@call.recipient_mark} size={20} />
      </span>
      {@call.target}
      <span :if={@instance}>on <.instance_tag name={@instance} class="align-middle" /></span>
      <ShellComponents.lamp
        :if={@call.recipient_state}
        kind={remote_lamp(@call.recipient_state.kind)}
        variant={:text}
        data-state={@call.recipient_state.kind}
        class="ml-1 align-middle whitespace-normal!"
      >
        {@call.recipient_state.words}
      </ShellComponents.lamp>
    </span>
    """
  end

  defp remote_icon(%{kind: kind}) when kind in [:queued, :held], do: Ontic.Icons.of(:queued)
  defp remote_icon(%{kind: :failed}), do: "hero-exclamation-circle-micro"
  defp remote_icon(%{kind: :denied}), do: "hero-no-symbol-micro"
  defp remote_icon(nil), do: "hero-paper-airplane-micro"

  defp remote_lamp(:held), do: "turn"
  defp remote_lamp(:failed), do: "stuck"
  defp remote_lamp(_kind), do: "quiet"

  defp remote_failure(call, instance) do
    %{
      what: "A message to #{call.target} on #{instance} was not delivered",
      error: call.recipient_state.words,
      at: call[:sent_at],
      records: [{"peer_outbox", call[:outbox_id]}],
      modules: ["Ontic.Fleet.Outbox", "Ontic.Fleet.Peer", "Ontic.Messages"]
    }
  end

  # A session on another of the owner's machines opens on /instances.
  defp remote_session_path(instance, id),
    do: "/instances/#{URI.encode(instance)}/sessions/#{URI.encode(id)}"

  ## Turn spine and turn index

  @doc "Session info's button for Find, as the phone header has no room for it."
  def find_phone(assigns) do
    ~H"""
    <.button
      id="thread-find-phone"
      type="button"
      size="sm"
      phx-click="find_open"
      aria-controls="thread-find"
      class="desk:hidden"
    >
      Find in this thread
    </.button>
    """
  end

  @doc """
  Find in this thread (ontic.web.threads.req.thread_find): an opaque bar
  that hangs under the thread's header over the prose, so opening it moves
  nothing, and that stays put as they scroll. It holds the field, the count
  ("2 of 14", "No matches"), Older match (Enter) and Newer match
  (Shift+Enter), and Close (Escape in the field). Matches count from the
  newest. The `.ThreadFind` hook keeps Enter and Shift+Enter in the field
  and marks the words that matched in the entry the page lands on (the
  `thread-find` CSS highlight), and the bar carries `data-band="top"`, so
  the Reveal hook lands a match under it.
  """
  attr :find, :map, required: true

  def thread_find(assigns) do
    assigns = assign(assigns, form: to_form(%{"q" => assigns.find.query}, as: :find))

    ~H"""
    <div
      id="thread-find"
      data-band="top"
      phx-hook=".ThreadFind"
      role="search"
      aria-label="Find in this thread"
      class="absolute inset-x-0 top-full border-b border-line bg-canvas"
    >
      <div class="mx-auto flex max-w-(--o-layout-column) items-center gap-2 px-3 py-1 desk:px-6">
        <.form
          for={@form}
          id="thread-find-form"
          phx-change="find"
          phx-submit="find_step"
          class="flex min-w-0 flex-1 items-center gap-2"
        >
          <.icon name="hero-document-magnifying-glass-mini" class="size-4 shrink-0 text-icon" />
          <.input
            field={@form[:q]}
            id="thread-find-input"
            type="text"
            size="sm"
            bare
            placeholder="Find in this thread"
            autocomplete="off"
            enterkeyhint="search"
            phx-debounce="200"
            phx-keydown="find_close"
            phx-key="Escape"
            phx-mounted={JS.focus()}
            aria-describedby="thread-find-count"
            class="min-w-0 flex-1"
          />
          <input type="hidden" name="dir" value="older" data-find-dir />
        </.form>
        <span
          id="thread-find-count"
          role="status"
          aria-live="polite"
          class="flex shrink-0 items-center gap-1.5 pl-1 text-meta tabular-nums text-graphite"
        >
          <.spinner :if={@find.searching} size="sm" />{find_count(@find)}
        </span>
        <.icon_button
          id="thread-find-older"
          icon="hero-chevron-up-mini"
          label="Older match"
          phx-click="find_step"
          phx-value-dir="older"
          disabled={@find.matches == []}
        />
        <.icon_button
          id="thread-find-newer"
          icon="hero-chevron-down-mini"
          label="Newer match"
          phx-click="find_step"
          phx-value-dir="newer"
          disabled={@find.matches == []}
        />
        <.icon_button
          id="thread-find-close"
          icon="hero-x-mark-mini"
          label="Close find"
          phx-click="find_close"
        />
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".ThreadFind">
      import {places} from "@/js/search_words.js"
      // The words that matched, marked in the entry the page landed on, read
      // case-insensitively from its text nodes. The marks touch no element,
      // so the thread's stream patches the entry as before.
      // What a search found is marked by the search's own rule, word by word.
      const ranges = (root, query, words) => {
        const found = []
        const needle = query.toLocaleLowerCase()
        if (!root || !needle) return found
        const add = (node, from, to) => {
          const range = new Range()
          range.setStart(node, from)
          range.setEnd(node, to)
          found.push(range)
        }
        const walker = document.createTreeWalker(root, NodeFilter.SHOW_TEXT)
        for (let node = walker.nextNode(); node; node = walker.nextNode()) {
          if (words) {
            for (const [from, to] of places(node.data, query)) add(node, from, to)
            continue
          }
          const text = node.data.toLocaleLowerCase()
          for (let at = text.indexOf(needle); at >= 0; at = text.indexOf(needle, at + needle.length)) {
            add(node, at, at + needle.length)
          }
        }
        return found
      }
      export default {
        mounted() {
          this.input = this.el.querySelector("#thread-find-input")
          this.main = this.el.closest("#main")
          this.band = new ResizeObserver(([entry]) => {
            this.main.style.setProperty("--o-thread-find-h", entry.borderBoxSize[0].blockSize + "px")
          })
          this.band.observe(this.el, {box: "border-box"})
          this.js().setAttribute(this.input, "data-preserve-focus", "thread-find-reveal")
          // LiveView blurs the active field on form submit. Use the same
          // step controls for Enter as for a tap, without submitting.
          this.input.addEventListener("keydown", e => {
            if (e.key !== "Enter" || e.isComposing) return
            e.preventDefault()
            this.el.querySelector(e.shiftKey ? "#thread-find-newer" : "#thread-find-older").click()
          })
          for (const button of this.el.querySelectorAll("#thread-find-older, #thread-find-newer")) {
            button.onmousedown = e => e.preventDefault()
          }
          this.entries = document.getElementById("entries")
          this.input.addEventListener("input", () => {
            this.query = ""
            this.mark()
          })
          this.observer = new MutationObserver(() => this.mark())
          this.observer.observe(this.entries, {childList: true, subtree: true, characterData: true, attributeFilter: ["open"]})
          this.handleEvent("thread-find:reveal", ({id, query, words}) => {
            if (this.input.value.trim() !== query) return
            this.current = id
            this.query = query
            this.words = words
            this.mark()
          })
        },
        mark() {
          if (!window.CSS || !CSS.highlights) return
          const current = new Highlight()
          const others = new Highlight()
          const entry = document.getElementById(this.current)
          if (this.query) {
            const bodies = "[data-entry=you] :is([data-bubble], [data-asked-about]), [data-entry=agent] .md-prose, " +
              "[data-entry=sent][open] [data-sent-body], [data-system-body]"
            for (const message of this.entries.querySelectorAll(bodies)) {
              const group = entry?.contains(message) ? current : others
              for (const range of ranges(message, this.query, this.words)) group.add(range)
            }
          }
          CSS.highlights.set("thread-find-other", others)
          CSS.highlights.set("thread-find", current)
        },
        destroyed() {
          this.observer.disconnect()
          this.band.disconnect()
          this.main.style.removeProperty("--o-thread-find-h")
          window.CSS?.highlights?.delete("thread-find")
          window.CSS?.highlights?.delete("thread-find-other")
        }
      }
    </script>
    """
  end

  defp find_count(%{query: query}) when byte_size(query) < 2, do: nil
  defp find_count(%{searching: ref, matches: []}) when ref != nil, do: "Searching"
  defp find_count(%{matches: []}), do: "No matches"

  defp find_count(%{matches: matches, index: index, more?: more?}),
    do: "#{(index || 0) + 1} of #{length(matches)}#{if more?, do: "+"}"

  @doc """
  Cmd+F or Ctrl+F in a thread opens Find in this thread
  (`thread_find/1`); pressed again while it is open, it goes to the
  browser's own find.
  """
  attr :open, :boolean, required: true

  def find_keys(assigns) do
    ~H"""
    <span id="thread-find-keys" phx-hook=".FindKeys" data-open={to_string(@open)} hidden></span>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".FindKeys">
      export default {
        mounted() {
          this.onKey = e => {
            const find = (e.metaKey || e.ctrlKey) && !e.altKey && !e.shiftKey && e.key.toLowerCase() === "f"
            if (!find || this.el.dataset.open === "true" || document.querySelector("dialog[data-top-layer][open]")) return
            e.preventDefault()
            this.pushEvent("find_open", {})
          }
          window.addEventListener("keydown", this.onKey)
        },
        destroyed() { window.removeEventListener("keydown", this.onKey) }
      }
    </script>
    """
  end

  @doc """
  The turn index (ontic.web.threads.req.turn_jump): `#turn-index`, a
  `<.sheet>` the browser holds, opened by More's `#turn-index-toggle`. On
  the desk it is a popover under the toggle; on the phone a
  bottom sheet at the 64 percent detent whose rows are 44 px tall. A
  pending ask or hold's row wraps its action to two lines with its lamp
  under it, since they act on it. It renders no rows: the `.ThreadRail` hook (`thread_rail/1`) fills
  `#turn-index-rows` from `#turn-index-proto` each time it opens, one row
  per prompt, switch divider and pending ask or hold in `#entries`, with
  "Last turn" first, which is their newest prompt and has no second row, and "Earlier messages" next while
  `#show-earlier` shows. The row for the turn in view carries aria-current and the 2 px ink bar, and takes focus.
  A pick reveals that entry (`#rail-reveal`) and leaves the sheet open for the next one: Escape,
  a tap outside or another page closes it. On a wide desk the thread makes room for it
  (`html[data-turn-index]` in app.css), so it covers no message.
  """
  def turn_index(assigns) do
    ~H"""
    <.sheet
      id="turn-index"
      trigger="#turn-index-toggle"
      anchor="#thread-more-toggle"
      follow
      focus="#turn-index-rows [aria-current=true]"
      detents={[:medium, :large]}
      pad={false}
      role="dialog"
      aria-labelledby="turn-index-title"
    >
      <%!-- What a pick shows on the phone lands above the sheet, not under it. --%>
      <span data-band="bottom" class="h-px shrink-0 desk:hidden" aria-hidden="true"></span>
      <%!-- The title stays put over an opaque fill and a hairline, so no
           scrolled row shows behind it. --%>
      <p
        id="turn-index-title"
        class="shrink-0 border-b border-line bg-raised px-4 pt-1 pb-2 text-meta font-semibold text-graphite desk:px-3.5 desk:pt-3"
      >
        Jump to a turn
      </p>
      <%!-- The hook shows it once the thread has a switch, and counts them. --%>
      <div
        id="turn-index-filter"
        phx-update="ignore"
        hidden
        class="shrink-0 border-b border-line bg-raised px-4 py-2 desk:px-3.5"
      >
        <.segmented
          id="turn-index-only"
          label="Turns shown"
          size="sm"
          lit_by={:aria}
          value="all"
          options={[%{value: "all", label: "All turns"}, %{value: "switches", label: "Switches"}]}
        />
      </div>
      <ol
        id="turn-index-rows"
        phx-update="ignore"
        class="o-turn-index grid min-h-0 flex-1 content-start overflow-y-auto overscroll-contain px-2"
      >
      </ol>
      <%!-- Every row leads with one mark column, so the text starts on one
           edge: empty on their own prompts, the sender on deliveries, the
           harness on a switch and the turn diamond on what waits on them. --%>
      <template id="turn-index-proto">
        <li data-proto="row" class="min-w-0">
          <.button
            type="button"
            intent={:tertiary}
            size="sm"
            class={["w-full justify-start text-left", current_bar(:row)]}
          >
            <span data-slot="mark" class="flex w-4 shrink-0 items-center justify-center"></span>
            <span data-slot="text" class="min-w-0 flex-1 truncate font-regular text-ink"></span>
            <span data-slot="at" class="shrink-0 text-caption text-graphite tabular-nums"></span>
          </.button>
        </li>
        <%!-- A model the program did not name itself says so on a line of its own. --%>
        <li data-proto="asked-row" class="min-w-0">
          <.button
            type="button"
            intent={:tertiary}
            size="sm"
            class={["w-full justify-start py-1 text-left", current_bar(:row)]}
          >
            <span data-slot="mark" class="flex w-4 shrink-0 items-center justify-center"></span>
            <span class="grid min-w-0 flex-1">
              <span data-slot="text" class="truncate font-regular text-ink"></span>
              <span data-slot="asked" class="truncate text-caption font-regular text-graphite"></span>
            </span>
            <span data-slot="at" class="shrink-0 text-caption text-graphite tabular-nums"></span>
          </.button>
        </li>
        <li data-proto="hold-row" class="min-w-0">
          <.button
            type="button"
            intent={:tertiary}
            size="sm"
            class={["w-full items-start justify-start py-1.5 text-left", current_bar(:row)]}
          >
            <span
              data-slot="mark"
              class="flex h-(--o-lh-meta) w-4 shrink-0 items-center justify-center"
            >
            </span>
            <span class="grid min-w-0 flex-1 gap-0.5">
              <span
                data-slot="text"
                class="line-clamp-2 font-regular whitespace-normal text-ink wrap-anywhere"
              >
              </span>
              <span class="flex items-center gap-2 text-caption">
                <b class="font-semibold text-turn-ink">{Presence.word(:waiting)}</b>
                <span data-slot="at" class="text-graphite tabular-nums empty:hidden"></span>
              </span>
            </span>
          </.button>
        </li>
        <li data-proto="empty" class="px-2 py-3 text-meta text-graphite">
          No turns yet. Your first message starts one.
        </li>
        <span data-proto="hold">
          <ShellComponents.lamp kind="turn" variant={:text} class="[&>b]:absolute">
            <span class="sr-only">{Presence.word(:waiting)}</span>
          </ShellComponents.lamp>
        </span>
        <span data-proto="earlier"><.icon name="hero-arrow-up-mini" class="size-4 text-icon" /></span>
        <.harness_mark :for={harness <- harness_keys()} harness={harness} data-proto={harness} />
      </template>
    </.sheet>
    """
  end

  @doc """
  The turn spine (ontic.web.threads.req.turn_spine): `#thread-rail`, a
  sticky strip in the margin left of the thread's lane, with one tick per
  prompt, switch divider and pending ask or hold in `#entries`. A peer or
  system tick is half as wide as a human tick. A switch gets a longer line
  in its harness's color and a pending ask or hold an outlined turn-ink
  diamond. The tick in view grows and turns ink. Past 80 ticks prompts are sampled, never a
  switch or a hold. It needs two landmarks and 32 px clear of
  the agent's hanging mark, so it is gone on the phone and on narrow
  desks. With a pointer that hovers, a tick shows one opaque card beside
  it: who or what, its time and its first words. A click reveals that
  entry through `#rail-reveal`. The strip is pointer only and
  aria-hidden: the turn index (`turn_index/1`) carries the same jumps for
  the keyboard, screen readers and the phone.

  The `.ThreadRail` hook builds the ticks from the DOM the server already
  sent, so the page holds no assign and runs no query for them. It reads
  layout only on a scroll frame (`#main`'s passive scroll listener, one
  requestAnimationFrame per frame, the turn in view found from the last
  one's neighbors or by binary search), when `#main` or the lane changes
  width, and on hover. A keystroke or a streamed delta reads none
  (ontic.web.threads.req.typing_off_layout).
  """
  def thread_rail(assigns) do
    ~H"""
    <div
      id="thread-rail"
      phx-hook=".ThreadRail"
      phx-update="ignore"
      class="pointer-events-none sticky top-(--o-row-lg) layer-sticky h-0"
    >
      <%!-- Holds the marks' place while the thread's messages are on their way. --%>
      <div data-rail-wait hidden aria-hidden="true" class="o-rail-wait o-loading-delayed absolute">
        <i :for={_ <- 1..5}></i>
      </div>
      <div data-rail hidden class="o-rail">
        <div
          data-track
          aria-hidden="true"
          class="o-rail-track pointer-events-auto absolute w-10 rounded-md"
        >
        </div>
        <div data-marks aria-hidden="true" class="absolute top-1/2"></div>
        <.button
          data-earlier-turns
          type="button"
          intent={:tertiary}
          size="xs"
          class="pointer-events-auto absolute top-1/2 block h-auto w-12 px-1 text-start font-regular whitespace-normal tabular-nums"
        >
        </.button>
        <%!-- The middle row is the turn a click on the strip goes to. --%>
        <div
          data-roll
          hidden
          aria-hidden="true"
          class="o-rail-roll pointer-events-auto absolute top-1/2 layer-menu h-75 w-96 cursor-pointer overflow-hidden rounded-xl border border-line bg-raised shadow-pop"
        >
          <div
            :for={place <- -3..3}
            data-row
            data-middle={place == 0}
            class="absolute inset-x-2.5 top-1/2 grid h-15 content-center gap-px rounded-md px-3 data-middle:h-22 data-middle:bg-well"
          >
            <p class="flex min-w-0 items-start gap-1.5 text-meta">
              <span
                data-slot="mark"
                class="flex min-h-(--o-lh-meta) shrink-0 items-center empty:hidden"
              >
              </span>
              <b
                data-slot="title"
                class="line-clamp-1 min-w-0 flex-1 font-semibold text-ink wrap-anywhere in-data-middle:line-clamp-2 data-[kind=hold]:text-turn-ink"
              >
              </b>
            </p>
            <span data-slot="at" class="truncate text-caption text-graphite tabular-nums"></span>
          </div>
        </div>
      </div>
      <%!-- Which model answered the turn in view, while they read back. It keeps its place while
      it is not shown, so a jump lands clear of it before it comes. --%>
      <.button
        id="scrollback-provenance"
        data-reveal-clear
        type="button"
        size="xs"
        floating
        inert
        class="pointer-events-auto absolute top-2 left-1/2 w-max max-w-11/12 -translate-x-1/2 gap-1.5 rounded-full! px-3 text-caption shadow-xs inert:invisible data-under:invisible desk:h-7"
      >
        <span data-slot="mark" class="flex shrink-0 items-center"></span>
        <b data-slot="harness" class="shrink-0 font-semibold text-ink empty:hidden max-desk:hidden">
        </b>
        <b data-slot="model" class="min-w-0 truncate font-semibold text-ink"></b>
        <span data-slot="turn" class="shrink-0 font-regular text-graphite tabular-nums"></span>
      </.button>
    </div>
    <.reveal id="rail-reveal" on="rail:reveal" />
    <script :type={Phoenix.LiveView.ColocatedHook} name=".ThreadRail">
      // The turn spine and the turn index (ThreadComponents.thread_rail/1,
      // turn_index/1). Landmarks are the owner's prompts, switch dividers and
      // pending asks and holds in #entries. Where the owner wrote fewer than two prompts, the
      // messages of agents are landmarks too, so a thread that agents drive has its spine. The
      // server counts by the same rule (ThreadLive.Marks). They are read again one frame after
      // #entries or #thread-body gain or lose a child, so ThreadScroll has
      // restored the reader's place after Show earlier first, and when a pending
      // object's data-status changes. No observer watches a subtree, so a
      // streamed delta reads nothing. The turn in view is the last landmark
      // whose top sits above a line a quarter down the band under the header,
      // or the last one on screen at the thread's end. It is found on a scroll
      // frame from the last one's neighbors, else by binary search. A mark or a
      // row lets ThreadScroll go (ontic:reveal) and hands the entry to the one
      // Reveal hook (#rail-reveal), which lands, focuses and flashes it. From a
      // row the focus stays in the index, which stays open for the next pick.
      //
      // The strip is a drum: the marks stand at even angles, so those far from the middle draw
      // close and faint. At rest its middle is the turn in view. While the pointer is on it the
      // wheel turns the drum alone, faster as they go on, and the roll beside it shows the turns
      // around its middle, which is where a click goes. Afterwards it turns back. What the page
      // does not hold comes from the server, PAGE turns at a time.
      const SEEN = 9.4, ANGLE = 0.16, RADIUS = 88, TICK = 20, PAGE = 30, REST_MS = 120, LEAVE_MS = 260
      // How many older pages a mark may load to reach its turn, and for how long.
      const FETCH_PAGES = 12, FETCH_MS = 20000
      // How far under the header the pill reaches, on the phone too, with a little room.
      const PILL = 60
      const LANDMARK = ":scope > [data-entry=you], :scope > [data-entry=sent][data-turn], :scope > [data-entry=switch-divider], section[data-pill][data-status=pending]"
      const still = () => matchMedia("(prefers-reduced-motion: reduce)").matches
      const words = el => (el?.textContent || "").replace(/\s+/g, " ").trim()
      export default {
        mounted() {
          this.main = document.getElementById("main")
          this.body = document.getElementById("thread-body")
          this.entries = document.getElementById("entries")
          this.top = document.getElementById("thread-top")
          this.sheet = document.getElementById("turn-index")
          this.rows = document.getElementById("turn-index-rows")
          this.protos = document.getElementById("turn-index-proto")?.content
          this.rail = this.el.querySelector("[data-rail]")
          this.track = this.el.querySelector("[data-track]")
          this.layer = this.el.querySelector("[data-marks]")
          this.count = this.el.querySelector("[data-earlier-turns]")
          this.roll = this.el.querySelector("[data-roll]")
          this.waiting = this.el.querySelector("[data-rail-wait]")
          this.pill = this.el.querySelector("#scrollback-provenance")
          this.filter = document.getElementById("turn-index-filter")
          if (!this.main || !this.body || !this.entries || !this.protos) return
          this.marks = []
          this.ticks = new Map()
          this.spare = []
          this.count.replaceChildren(this.number = document.createTextNode(""))
          this.places = new Map()
          this.current = -1
          // Where the drum stands and where it turns to, as places in the marks.
          this.pos = this.aim = 0
          this.turning = false
          this.forget()
          this.room = false
          this.shown = false
          this.widths = new Map()
          this.heights = new Map()
          this.hovers = matchMedia("(hover: hover)")
          this.queue = () => { this.frame ||= requestAnimationFrame(() => { this.frame = null; this.sync() }) }
          this.rebuild = () => { this.dirty ||= requestAnimationFrame(() => { this.dirty = null; this.build() }) }
          this.ro = new ResizeObserver(entries => this.measure(entries))
          for (const el of [this.main, this.body, this.top]) if (el) this.ro.observe(el)
          this.mo = new MutationObserver(this.rebuild)
          this.mo.observe(this.entries, {childList: true})
          if (this.entries.parentElement !== this.body) this.mo.observe(this.entries.parentElement, {childList: true})
          this.mo.observe(this.body, {childList: true, attributes: true, attributeFilter: ["data-earlier-turns", "data-earlier-agent-turns", "data-loading"]})
          this.held = new MutationObserver(this.rebuild)
          this.state = new MutationObserver(() => this.index())
          if (this.sheet) this.state.observe(this.sheet, {attributes: true, attributeFilter: ["data-state"]})
          const choose = e => {
            const row = e.target.closest?.("[data-i]")
            if (!row) return
            const i = row.dataset.i
            if (i !== "earlier") {
              this.picked = this.marks[+i]?.el?.id
              this.queue()
            }
            i === "earlier" ? this.earlier() : "last" in row.dataset ? this.lastSent() : this.jump(+i)
          }
          // The picked row stays the current one until they scroll the page or close the index.
          const moved = e => {
            this.stop()
            if (!this.sheet?.contains(e.target)) this.picked = null
          }
          this.listeners = [
            ...["wheel", "touchstart"].map(type => [window, type, moved]),
            [this.main, "scroll", this.queue],
            ...[this.track, this.roll].flatMap(el => [
              [el, "pointerenter", e => this.wait(e)],
              [el, "pointermove", e => this.wait(e)],
              [el, "pointerleave", () => this.closeSoon()],
            ]),
            [this.track, "click", () => this.jump(this.middle())],
            [this.roll, "click", e => { const row = e.target.closest("[data-row]"); if (row) this.jump(+row.dataset.i) }],
            [this.count, "click", () => this.first()],
            [this.rows, "click", choose],
            [this.pill, "click", () => this.epoch()],
            [this.filter, "click", e => { const b = e.target.closest("[data-value]"); if (b) this.only(b.dataset.value) }],
            [window, "phx:page-loading-start", e => { if (["patch", "redirect"].includes(e.detail?.kind)) this.close() }],
          ]
          for (const [target, type, fun] of this.listeners) target?.addEventListener(type, fun, {passive: true})
          // It turns the drum and not the thread, so it is not passive.
          this.wheel = e => this.spin(e)
          for (const el of [this.track, this.roll]) el.addEventListener("wheel", this.wheel, {passive: false})
          this.handleEvent("turn-marks", page => this.learn(page))
          this.handleEvent("turn-elsewhere", asked => this.readBack(asked))
          this.handleEvent("turn-models", ({rows}) => {
            for (const {id, note} of rows) {
              const slot = document.getElementById(id)?.querySelector("[data-slot=model]")
              const text = note ? "· " + note : ""
              if (slot && slot.textContent !== text) slot.textContent = text
            }
            this.asked.clear()
            this.queue()
          })
          this.build()
        },
        // What it asked for when the line broke gets no answer, so it asks again.
        reconnected() {
          this.asked?.clear()
          if (this.shown) this.ask(this.turning ? this.aim : Math.max(this.current, 0))
        },
        destroyed() {
          this.ro?.disconnect()
          this.mo?.disconnect()
          this.held?.disconnect()
          this.state?.disconnect()
          for (const [target, type, fun] of this.listeners || []) target?.removeEventListener(type, fun)
          if (this.frame) cancelAnimationFrame(this.frame)
          if (this.dirty) cancelAnimationFrame(this.dirty)
          for (const el of [this.track, this.roll]) el?.removeEventListener("wheel", this.wheel)
          cancelAnimationFrame(this.moving)
          clearTimeout(this.leaving)
          clearTimeout(this.resting)
          this.stop()
          delete document.documentElement.dataset.turnIndex
        },
        // The spine shows only when the lane's text edge leaves the 24 px
        // hanging mark (36 px left of it) 32 px clear of #main's left edge
        // and #main actually scrolls. Only a change of width moves the lane;
        // a height change queues one sync frame so the spine appears once the
        // thread overflows and hides again if it stops scrolling.
        measure(entries) {
          let moved = false, resized = false
          for (const e of entries) {
            const w = e.contentRect.width, h = e.contentRect.height
            if (e.target === this.top || this.widths.get(e.target) !== w) moved = true
            if (this.heights.get(e.target) !== h) resized = true
            this.widths.set(e.target, w)
            this.heights.set(e.target, h)
          }
          if (!moved) {
            if (resized) this.queue()
            return
          }
          const m = this.main.getBoundingClientRect(), b = this.body.getBoundingClientRect()
          const edge = b.left + (parseFloat(getComputedStyle(this.body).paddingLeft) || 0)
          this.band = this.top ? this.top.getBoundingClientRect().bottom : m.top
          // The track hugs the hung mark's column, 12 px clear of it, so it
          // reads as the thread's own map; its roll follows it. The track
          // is 28 px wide (w-7), read as a constant since it may be hidden.
          const x = Math.max(4, Math.round(edge - this.el.getBoundingClientRect().left - 36 - 12 - 28))
          this.track.style.left = x - 4 + "px"
          this.layer.style.left = x + "px"
          this.waiting.style.left = x + "px"
          // It hangs under the header, which can be taller than the strip's own place under it.
          const over = this.top ? this.top.offsetHeight - parseFloat(getComputedStyle(this.el).top) : 0
          this.pill.style.top = Math.max(0, Math.round(over)) + 8 + "px"
          this.count.style.left = x - 4 + "px"
          this.roll.style.left = x + 44 + "px"
          this.room = edge - m.left - 36 >= 32
          this.queue()
        },
        show(on) {
          if (on === this.shown) return
          this.shown = on
          this.rail.hidden = !on
          if (!on) return this.rest()
          this.draw()
          this.ask(Math.max(this.current, 0))
        },
        landmarks() {
          const marks = []
          // What waits in a linked thread stands under its messages.
          const holds = document.getElementById("remote-holds")
          if (holds !== this.waits) {
            this.waits = holds
            if (holds) this.mo.observe(holds, {childList: true})
          }
          for (const row of [...this.entries.children, ...(holds ? [holds] : [])]) {
            for (const el of row.querySelectorAll(LANDMARK)) {
              const entry = el.dataset.entry
              if (entry === "you") {
                // What an agent sent in their place is not their turn.
                if (!el.querySelector("[data-from]"))
                  marks.push({el: row, kind: "you", text: words(el.querySelector("[data-bubble]")), at: el.dataset.stamp || ""})
              } else if (entry === "sent") {
                marks.push({el: row, kind: "you", from: el.dataset.author, text: words(el.querySelector("[data-sent-body]")).slice(0, 400), at: el.dataset.stamp || ""})
              } else if (entry === "switch-divider") {
                const mark = el.querySelector("svg[data-harness]")
                marks.push({el: row, kind: "switch", harness: el.dataset.harness, mark, text: el.dataset.label || "", at: el.dataset.stamp || ""})
              } else if (el.id) {
                marks.push({el, kind: "hold", text: el.dataset.pill || "", at: ""})
              }
            }
          }
          return marks
        },
        build() {
          if (this.path !== location.pathname) this.forget()
          const {earlierTurns: own, earlierAgentTurns: sent} = this.body.dataset
          let marks = this.landmarks()
          // Who the marks stand for. While they read an older part, the server alone knows how
          // many turns of the owner come after it.
          const agents = this.ownersAlone !== true && (+own || 0) + marks.filter(m => m.kind === "you" && !m.from).length < 2
          if (agents !== this.agents) {
            this.agents = agents
            this.unlearn()
          }
          if (!agents) marks = marks.filter(m => !m.from)
          this.marks = marks
          this.held.disconnect()
          for (const m of marks) if (m.kind === "hold") this.held.observe(m.el, {attributes: true, attributeFilter: ["data-status"]})
          // How many of these turns come before the ones on the page. The server counts them
          // when it reads a page. An older Ontic says nothing of those of agents. When the first
          // rows leave a long page it says nothing, and the turns that stay keep their place.
          const told = !agents ? own : own === undefined || sent === undefined ? undefined : String(+own + +sent), yours = marks.filter(m => m.kind === "you")
          const kept = told === this.told ? yours.findIndex(m => this.places.has(m.el.id)) : -1
          this.unloaded = Math.max(0, kept < 0 ? +told || 0 : this.places.get(yours[kept].el.id) - kept)
          this.told = told
          this.unsure = told === undefined && !!document.getElementById("show-earlier")
          let turns = this.unloaded, led = false
          for (const m of marks) {
            m.before = turns
            if (m.kind === "switch") led = true
            // Whether the page draws the switch before this turn itself.
            if (m.kind === "you") { m.led = led; led = false; turns++ }
          }
          // After a switch each answer can be one of an earlier model.
          const switched = marks.filter(m => m.kind === "switch").length
          if (switched !== this.switched) this.asked.clear()
          this.switched = switched
          this.places = new Map(yours.map(m => [m.el.id, m.before]))
          // A turn the page does not hold has its mark too, in its place, so the spine shows the
          // whole thread at once and none of it moves when that turn comes.
          // While they read an older part, so do the ones after it.
          const newer = this.body.dataset.hasNewer === "true"
          const after = newer && this.total ? Math.max(0, this.total - turns) : 0
          const bare = (n, from) => Array.from({length: n}, (_, i) => ({kind: "you", before: from + i, text: "", at: ""}))
          this.loaded = marks.length
          this.marks = marks = [...bare(this.unloaded, 0), ...marks, ...bare(after, turns)]
          this.current = -1
          // The newest turns can have more to tell by now.
          this.asked.delete(this.page((this.total ?? turns) - 1))
          if (newer && this.total === null) this.ask(this.unloaded)
          if (this.open()) this.fill()
          this.queue()
          if (this.fetching) this.fetch()
          else if (this.turning) this.turn(this.aim, true)
        },
        // What the server told of the turns, by their number. Another thread starts anew.
        forget() {
          this.path = location.pathname
          this.agents = this.ownersAlone = null
          this.unlearn()
          this.only("all")
        },
        unlearn() {
          this.places = new Map()
          this.said = new Map()
          this.asked = new Set()
          this.total = null
          this.turnedTo = new Map()
        },
        page(n) { return Math.max(0, n - n % PAGE) },
        // Asks for the turns around landmark i once.
        ask(i) {
          for (const at of [i - 3, i + 3]) {
            const n = this.marks[Math.max(0, Math.min(this.marks.length - 1, at))]?.before
            if (n === undefined || this.asked.has(this.page(n))) continue
            this.asked.add(this.page(n))
            this.pushEvent("turn_marks", {from: this.page(n), path: this.path})
          }
        },
        learn({path, total, marks, switches, agents}) {
          if (path !== this.path) return
          if (this.agents && !agents) {
            // The numbers are those of the owner's turns. An older Ontic knows no others.
            if (agents !== false || total < 2) return
            this.ownersAlone = true
            return this.rebuild()
          }
          // The owner just wrote the second one, and the server did not count it yet.
          if (agents && !this.agents) return this.asked.clear()
          const known = this.total
          this.total = total
          for (const m of marks) this.said.set(m.n, m)
          this.turnedTo = new Map((switches || []).map(s => [s.n, s]))
          if (known !== total && this.body.dataset.hasNewer === "true") this.rebuild()
          if (this.shown) this.draw()
          if (this.open()) this.fill()
          this.tell()
        },
        middle() { return Math.max(0, Math.min(this.marks.length - 1, Math.round(this.pos))) },
        // Draws the marks and the roll. It writes transforms and opacity and reads no layout. It runs
        // on every frame of a turn, so it keeps its elements and writes the rest only when it changes:
        // a node or an attribute that changes here can restyle the whole page through a :has() rule.
        draw() {
          const marks = this.marks, hot = this.turning ? this.middle() : -1, seen = new Set()
          const put = (i, turn) => {
            const m = marks[i], key = m.kind === "you" ? m.before : m.el, now = i === this.current
            const said = m.kind === "you" ? this.said.get(m.before) : null
            // A question goes before an artifact. A switch on the page has a mark of its own.
            const asked = !!said?.asked, made = !asked && !!said?.artifacts.length
            const harness = m.harness || (!m.led && said?.switch?.harness), diamond = asked || m.kind === "hold"
            let tick = this.ticks.get(key)
            if (!tick) {
              tick = this.spare.pop() || this.layer.appendChild(document.createElement("i"))
              if (tick.dataset.kind !== m.kind) tick.dataset.kind = m.kind
              this.ticks.set(key, tick)
            }
            seen.add(key)
            tick.toggleAttribute("data-current", now)
            tick.toggleAttribute("data-hot", i === hot)
            if (!harness) delete tick.dataset.harness
            else if (tick.dataset.harness !== harness) tick.dataset.harness = harness
            tick.toggleAttribute("data-artifact", made)
            tick.toggleAttribute("data-asked", asked)
            const from = m.from || said?.from
            const deep = Math.cos(turn), near = hot < 0 ? 0 : Math.exp(-(((i - hot) / 1.6) ** 2))
            const length = now ? 26 : (harness ? 14 : from ? 8 : 11) + 10 * near
            const scale = made || diamond ? 0.6 + 0.4 * deep : length * (0.55 + 0.45 * deep) / TICK
            tick.style.opacity = m.kind === "hold" || now || i === hot ? 1 : Math.max(0.12, deep ** 1.4).toFixed(2)
            tick.style.transform = `translateY(${(RADIUS * Math.sin(turn)).toFixed(1)}px) ${diamond ? "rotate(45deg) scale" : made ? "scale" : "scaleX"}(${scale.toFixed(2)})`
          }
          const first = Math.max(0, Math.ceil(this.pos - SEEN)), last = Math.min(marks.length - 1, Math.floor(this.pos + SEEN))
          for (let i = first; i <= last; i++) put(i, (i - this.pos) * ANGLE)
          // What waits on them always shows, at the drum's end when it is far.
          for (let i = this.unloaded; i < this.unloaded + this.loaded; i++)
            if (marks[i].kind === "hold" && (i < first || i > last)) put(i, Math.sign(i - this.pos) * Math.PI / 2)
          for (const [key, tick] of this.ticks) if (!seen.has(key)) {
            tick.style.opacity = 0
            for (const name of ["data-kind", "data-current", "data-hot"]) tick.removeAttribute(name)
            this.spare.push(tick)
            this.ticks.delete(key)
          }
          // The number stands where not every earlier turn has a mark of its own.
          // A switch or a hold stands in the turn above it.
          const at = marks[hot < 0 ? Math.max(this.current, 0) : hot]
          const before = Math.max(0, (at?.before ?? 0) - (at?.kind === "you" ? 0 : 1))
          const set = (el, name, value) => { if (el[name] !== value) el[name] = value }
          // At the first turn there is none to tell of.
          const none = !before && !this.unsure && !this.fetching
          set(this.count, "hidden", none || !(this.unloaded || this.unsure || this.current > SEEN))
          set(this.count, "ariaBusy", String(!!this.fetching))
          const turns = " earlier turn" + (before === 1 ? "" : "s")
          set(this.number, "data", this.fetching ? "Loading" : before + (this.unsure ? "+" : "") + turns)
          const name = "Show " + before + (this.unsure ? " or more" : "") + turns
          if (this.count.title !== name) { this.count.title = name; this.count.setAttribute("aria-label", name) }
          set(this.roll, "hidden", !this.turning)
          if (this.turning) this.cards(hot)
        },
        // The turns around the drum's middle: their words, when, and what was made there.
        cards(middle) {
          this.roll.querySelectorAll("[data-row]").forEach((row, k) => {
            const i = middle - 3 + k, m = this.marks[i]
            row.hidden = !m
            if (!m) return
            const from = i - this.pos, far = Math.abs(from)
            const y = Math.sign(from) * (Math.min(far, 1) * 76 + Math.max(0, far - 1) * 46)
            row.dataset.i = i
            row.style.opacity = k === 3 ? 1 : Math.max(0, 1.05 - 0.3 * far).toFixed(2)
            row.style.transform = `translateY(calc(-50% + ${y.toFixed(1)}px)) scale(${(1 - 0.07 * Math.min(far, 3)).toFixed(3)})`
            const {title, at} = this.card(m)
            const key = m.kind + title + at
            if (row.dataset.said === key) return
            row.dataset.said = key
            this.put(row, {...m, at}, title, "")
          })
        },
        card(m) {
          if (m.kind === "hold") return {title: words(this.proto("hold")), at: m.text}
          if (m.kind === "switch") return {title: "Switched to " + m.text, at: m.at}
          const said = this.said.get(m.before)
          const when = said ? [!said.stamp.startsWith(said.ago) && said.ago, said.stamp, said.answer?.words, !m.led && said.switch && "Switched to " + said.switch.label, said.asked && "Asked you", ...said.artifacts].filter(Boolean).join(" · ") : m.at
          return {
            title: this.titled(m, said) || (m.el ? "You" : "Turn " + (m.before + 1)),
            at: this.short === m.before && !m.el ? "Read back to turn " + (this.unloaded + 1) + " so far. Click again to go on." : when,
          }
        },
        // Its first words, after the name of the agent that wrote them.
        titled(m, said) {
          return [m.from || said?.from, m.text || said?.words].filter(Boolean).join(": ")
        },
        // A pointer that rests on the strip opens the roll, one that crosses it does not.
        wait(e) {
          if (this.turning) return clearTimeout(this.leaving)
          if (this.resting && Math.abs(e.movementX) < 2) return
          clearTimeout(this.resting)
          this.resting = setTimeout(() => this.enter(), REST_MS)
        },
        enter() {
          clearTimeout(this.resting)
          this.resting = null
          if (!this.hovers.matches || !this.marks.length) return
          clearTimeout(this.leaving)
          if (!this.turning) this.turn(this.current < 0 ? this.pos : this.current)
        },
        closeSoon() {
          clearTimeout(this.resting)
          this.resting = null
          clearTimeout(this.leaving)
          if (!this.turning) return
          this.leaving = setTimeout(() => this.rest(), LEAVE_MS)
        },
        // One notch turns one landmark. Notches in quick order turn ever more.
        spin(e) {
          if (!this.hovers.matches || e.ctrlKey || !e.deltaY || Math.abs(e.deltaY) < Math.abs(e.deltaX)) return
          e.preventDefault()
          e.stopPropagation()
          this.enter()
          const now = performance.now()
          this.speed = now - (this.spun || 0) < 120 ? Math.min(6, this.speed + 0.35) : 1
          this.spun = now
          // A trackpad sends many small moves, so they add up to a notch.
          const lines = e.deltaMode ? 40 : 1
          this.turned = (Math.sign(this.turned || 0) === Math.sign(e.deltaY) ? this.turned : 0) + e.deltaY * lines / 40
          const notches = Math.trunc(this.turned)
          if (!notches) return
          this.turned -= notches
          this.turn(this.aim + Math.sign(notches) * Math.round(Math.min(3, Math.abs(notches)) * this.speed))
        },
        turn(i, atOnce = false) {
          this.turning = true
          this.rail.setAttribute("data-open", "")
          this.rollTo(i, atOnce)
          this.apart()
          this.ask(this.aim)
        },
        // On a low window the open roll reaches the pill, which then steps aside.
        apart() {
          if (this.pill.inert || this.pill.hasAttribute("data-under")) return
          const a = this.roll.getBoundingClientRect(), b = this.pill.getBoundingClientRect()
          this.pill.toggleAttribute("data-under", a.top < b.bottom + 4 && a.left < b.right && a.right > b.left)
        },
        // The roll closes, and the drum turns back to the turn in view.
        rest() {
          clearTimeout(this.leaving)
          this.turning = false
          this.turned = 0
          this.rail.removeAttribute("data-open")
          this.roll.hidden = true
          this.pill.removeAttribute("data-under")
          if (this.current >= 0) this.rollTo(this.current)
        },
        rollTo(i, atOnce = false) {
          this.aim = Math.max(0, Math.min(this.marks.length - 1, i))
          cancelAnimationFrame(this.moving)
          const step = () => {
            this.pos += (this.aim - this.pos) * 0.28
            if (Math.abs(this.aim - this.pos) < 0.02) this.pos = this.aim
            if (this.shown) this.draw()
            if (this.pos !== this.aim) this.moving = requestAnimationFrame(step)
          }
          if (atOnce || !this.shown || still()) this.pos = this.aim
          step()
        },
        open() { return this.sheet?.dataset.state === "open" },
        // The landmark in view: the last whose top is above the reading
        // line, found from the last pick's neighbors before a search.
        sync() {
          const s = this.main
          const scrollable = s.scrollHeight - s.clientHeight > 2
          const waits = this.room && this.body.dataset.loading === "true" && !this.marks.length
          if (this.waiting.hidden === waits) this.waiting.hidden = !waits
          this.show(this.room && scrollable && this.marks.length + (this.unsure ? 1 : 0) >= 2)
          // The last 120 px are the thread's end, unless later turns are still to load.
          this.back = this.body.dataset.hasNewer === "true" || s.scrollHeight - s.clientHeight - s.scrollTop > 120
          // At the page's top stands Show earlier, or why it failed, where the pill hangs. They win.
          const under = el => { const r = el.getBoundingClientRect(); return r.bottom > this.band && r.top < this.band + PILL }
          if (this.back && [...document.querySelectorAll("#show-earlier, #earlier-failure")].some(under)) this.back = false
          if ((!this.shown && !this.open() && !this.back) || !this.marks.length) return this.tell()
          const marks = this.marks, first = this.unloaded, n = first + this.loaded
          if (first === n) return this.light(n - 1)
          if (!marks[first].el.isConnected) return this.rebuild()
          const picked = this.picked ? marks.findIndex(m => m.el?.id === this.picked) : -1
          if (picked >= 0) return this.light(picked)
          const end = s.scrollHeight - s.clientHeight - s.scrollTop < 2
          const line = end ? window.innerHeight : this.band + (window.innerHeight - this.band) / 4
          const top = i => marks[i].el.getBoundingClientRect().top
          const fits = i => i >= first && i < n && top(i) <= line && (i + 1 === n || top(i + 1) > line)
          let i = this.current
          if (!fits(i)) {
            if (fits(i + 1)) i += 1
            else if (fits(i - 1)) i -= 1
            else {
              let low = first, high = n
              while (low < high) {
                const mid = (low + high) >> 1
                if (top(mid) <= line) low = mid + 1
                else high = mid
              }
              // Above the first one there is none before it.
              i = Math.max(low - 1, 0)
            }
          }
          this.light(i)
        },
        light(i) {
          if (i !== this.current) this.move(i)
          this.tell()
        },
        // The owner's turn that landmark m stands in, from 0. A hold stands in the turn above it.
        turnOf(m) { return Math.max(0, m.before - (m.kind === "hold" ? 1 : 0)) },
        // The pill says which model answered the turn in view, only while they read back.
        tell() {
          const m = this.back ? this.marks[this.current] : null, n = m ? this.turnOf(m) : 0
          const answer = m && this.said.get(n)?.answer
          // Once for each page of turns, and again after a switch.
          if (m) this.ask(this.current)
          if (this.pill.inert === !!answer) this.pill.inert = !answer
          const key = answer ? [answer.words, n, answer.earlier].join() : null
          if (!answer || this.pill.dataset.said === key) return
          this.pill.dataset.said = key
          const slot = name => this.pill.querySelector(`[data-slot=${name}]`)
          slot("mark").replaceChildren(...[this.proto(answer.harness)].filter(Boolean))
          const name = answer.words.slice(0, answer.words.length - (answer.model || "").length).trim()
          // The phone has no room for both, and the mark says the harness.
          slot("harness").textContent = answer.model ? name + " ·" : ""
          slot("model").textContent = answer.model || name
          slot("turn").textContent = "· Turn " + (n + 1) + (answer.earlier ? " · earlier model" : "")
          this.pill.title = "Go to where " + answer.words + " took over"
        },
        // Goes to the switch that brought the model in view, or to the first turn. The phone has
        // no strip, so there it opens the list.
        epoch() {
          if (matchMedia("(width < 47.5625rem)").matches) return document.getElementById("turn-index-toggle")?.click()
          const at = this.switches().filter(([i]) => i <= this.current).pop()
          this.jump(at ? at[0] : 0)
        },
        // Every switch with its place in the marks. One the page does not draw stands at the turn after it.
        switches() {
          return this.marks.flatMap((m, i) => {
            if (m.kind === "switch") return [[i, m]]
            if (m.kind !== "you" || m.led) return []
            // An older Ontic on a linked machine names only those of the turns it was asked for.
            const said = this.said.get(m.before), s = this.turnedTo.get(m.before) || (said?.switch && {...said.switch, stamp: said.stamp})
            return s ? [[i, {kind: "switch", el: m.el, mark: this.proto(s.harness), text: s.label, at: s.stamp}]] : []
          })
        },
        only(value) {
          this.shows = value
          for (const b of this.filter?.querySelectorAll("[data-value]") || []) b.setAttribute("aria-checked", String(b.dataset.value === value))
          if (!this.open()) return
          this.fill()
          this.showCurrent()
        },
        move(i) {
          this.current = i
          // Far away it stands there at once.
          if (this.turning) this.draw()
          else this.rollTo(i, Math.abs(i - this.pos) > SEEN)
          if (this.open()) this.mark()
          // The squares show at rest too, so the turns around it are read once.
          const n = this.marks[i].before
          if (this.shown && (this.total === null || !this.said.has(Math.min(n, this.total - 1)))) this.ask(i)
        },
        // Their first turn on the page, and the ones before it when there are more.
        first() {
          const i = this.marks.findIndex(m => m.kind === "you" && m.el)
          if (i >= 0) this.jump(i)
          this.earlier()
        },
        proto(name) { return this.protos.querySelector(`[data-proto="${name}"]`)?.cloneNode(true) },
        put(el, m, title, text) {
          const mark = el.querySelector("[data-slot=mark]")
          // A switch wears the harness mark its divider already draws, and
          // what waits the turn diamond; their own prompts need no mark.
          const glyph = m.kind === "you" ? null : m.mark?.cloneNode(true) || this.proto(m.kind)
          mark.replaceChildren(...[glyph].filter(Boolean))
          const head = el.querySelector("[data-slot=title]")
          if (head) { head.textContent = title; head.hidden = !title; head.dataset.kind = m.kind }
          const body = el.querySelector("[data-slot=text]")
          if (body) { body.textContent = text; body.hidden = !text }
          el.querySelector("[data-slot=at]").textContent = m.at
        },
        // The index opens: fill its rows and light the turn in view.
        index() {
          if (!this.open()) {
            this.picked = null
            return requestAnimationFrame(() => this.leave())
          }
          document.documentElement.dataset.turnIndex = ""
          this.sync()
          for (let i = this.unloaded; i < this.unloaded + this.loaded; i += PAGE) this.ask(i)
          this.fill()
          this.showCurrent()
        },
        // The room beside the thread goes once a press is over: a pointer down outside closes
        // the index, and what they press must not move before the click lands on it.
        leave() {
          if (this.open()) return
          if (!document.querySelector("#thread:active")) return void delete document.documentElement.dataset.turnIndex
          setTimeout(() => this.leave(), 50)
        },
        // The rows, the newest prompt first. While it is open the list and the focus stay
        // on the rows they were on, whatever comes or goes around them.
        fill() {
          if (!this.rows) return
          const list = this.rows, rows = [], switches = this.switches()
          this.filter.hidden = !switches.length
          this.filter.querySelector("[data-value=switches] span").textContent = `Switches (${switches.length})`
          const all = this.shows === "all" || !switches.length
          const focused = list.contains(document.activeElement) ? document.activeElement.dataset.key : null
          const seen = [...list.querySelectorAll("li:not(.sticky) > [data-key]:not([data-i=earlier])")]
            .find(b => b.getBoundingClientRect().bottom > list.getBoundingClientRect().top)
          const top = seen?.getBoundingClientRect().top
          const last = !all || this.body.dataset.hasNewer === "true" ? -1 : this.marks.findLastIndex(m => m.kind === "you" && m.el)
          if (last >= 0) {
            // It stays in view while the list scrolls.
            const li = this.row(this.marks[last], last, this.titled(this.marks[last]))
            const name = document.createElement("b")
            name.className = "mr-0.5 font-semibold"
            name.textContent = "Last turn"
            const text = li.querySelector("[data-slot=text]")
            text.prepend(name, " ")
            text.hidden = false
            // The way to the last one goes to what the owner sent.
            if (!this.marks[last].from) li.querySelector("button").dataset.last = ""
            li.classList.add("sticky", "top-0", "layer-sticky", "bg-raised", "pt-1")
            rows.push(li)
          }
          if (all && document.getElementById("show-earlier")) rows.push(this.row({kind: "earlier", at: ""}, "earlier", "Earlier messages"))
          if (!all) for (const [i, m] of switches) rows.push(this.row(m, i, "Switched to " + m.text))
          else this.marks.forEach((m, i) => {
            if (m.el && i !== last) rows.push(this.row(m, i, m.kind === "switch" ? "Switched to " + m.text : this.titled(m) || "You"))
          })
          if (!this.marks.length) rows.push(this.proto("empty"))
          list.replaceChildren(...rows)
          this.mark()
          const keyed = key => key && [...list.querySelectorAll("[data-key]")].find(b => b.dataset.key === key)
          const back = keyed(seen?.dataset.key)
          if (back) list.scrollTop += back.getBoundingClientRect().top - top
          if (focused) (keyed(focused) || back || list.querySelector("button"))?.focus({preventScroll: true})
        },
        row(m, i, text) {
          // A pending object's row wraps its action and puts its lamp under it.
          const answer = this.switched && m.kind === "you" ? this.said.get(m.before)?.answer : null
          const asked = answer && !answer.confirmed ? "Requested: " + answer.words : ""
          const li = this.proto(m.kind === "hold" ? "hold-row" : asked ? "asked-row" : "row")
          if (asked) li.querySelector("[data-slot=asked]").textContent = asked
          const button = li.querySelector("button")
          button.dataset.i = i
          button.dataset.key = m.el?.id || i
          button.dataset.preserveFocus = "rail-reveal"
          this.put(button, m, "", text)
          return li
        },
        // The row of the turn in view carries aria-current and its ink bar.
        mark() {
          for (const b of this.rows.querySelectorAll("[aria-current]")) b.removeAttribute("aria-current")
          // Among the switches alone it is the one that brought the model in view.
          const i = this.shows === "all" ? this.current : this.switches().filter(([i]) => i <= this.current).pop()?.[0]
          this.rows.querySelector(`[data-i="${i}"]`)?.setAttribute("aria-current", "true")
        },
        // The list opens at the turn in view. The last one leads the list, and what they
        // sent right before it stands at the end.
        showCurrent() {
          const list = this.rows, li = list.querySelector("[aria-current]")?.parentElement
          if (li) list.scrollTop = li.matches(".sticky") ? list.scrollHeight : li.offsetTop - list.clientHeight / 2
        },
        close() { if (this.open()) this.js().setAttribute(this.sheet, "data-state", "closed") },
        jump(i) {
          const m = this.marks[i]
          this.stop()
          this.short = null
          if (m && !m.el) {
            this.close()
            return this.go(m.before)
          }
          if (!m?.el.isConnected || !m.el.id) return
          this.rest()
          window.dispatchEvent(new CustomEvent("ontic:reveal"))
          window.dispatchEvent(new CustomEvent("phx:rail:reveal", {detail: {id: m.el.id}}))
        },
        // The server loads the page around that turn and lands on it. Where it cannot, the older
        // pages come one after the other.
        go(turn) {
          this.fetching = {turn, asked: true, timer: setTimeout(() => this.stop(), FETCH_MS)}
          this.rest()
          window.dispatchEvent(new CustomEvent("ontic:reveal"))
          this.pushEvent("go_to_turn", {n: turn})
        },
        readBack({n: turn}) {
          if (!this.fetching?.asked || this.fetching.turn !== turn) return
          this.stop()
          if (turn >= this.unloaded) return
          this.fetching = {turn, left: FETCH_PAGES, until: Date.now() + FETCH_MS, timer: setInterval(() => this.fetch(), 150)}
          this.fetch()
        },
        // Loads one older page after the other until the turn they chose is here, then goes to it.
        // A failed page says so itself, beside its Retry.
        fetch() {
          // Rows came and are not counted yet. build() comes back here once they are.
          if (this.dirty) return
          const {turn, from, left, until, asked} = this.fetching
          const i = this.marks.findIndex(m => m.kind === "you" && m.el && m.before === turn)
          if (asked) return i >= 0 ? this.stop() : undefined
          if (i >= 0) return this.jump(i)
          const button = document.getElementById("show-earlier"), first = this.entries.firstElementChild?.id
          if (!button || document.getElementById("retry-earlier")) return this.stop()
          if (Date.now() > until || (left === 0 && first !== from && !button.disabled)) {
            // Far up it takes more than one click, and its card says so where they still point.
            this.stop()
            this.short = turn
            if (this.track.matches(":hover")) this.turn(turn, true)
            return
          }
          if (left > 0 && first !== from && !button.disabled) {
            Object.assign(this.fetching, {from: first, left: left - 1})
            button.click()
            this.draw()
          }
        },
        stop() {
          if (!this.fetching) return
          clearInterval(this.fetching.timer)
          this.fetching = null
          this.draw()
        },
        // ThreadScroll finds it, as for the palette.
        lastSent() {
          window.dispatchEvent(new CustomEvent("ontic:last-sent"))
        },
        earlier() {
          const button = document.getElementById("show-earlier")
          if (button && !button.disabled) button.click()
        },
      }
    </script>
    """
  end

  attr :id, :string, required: true
  attr :class, :any, default: nil
  attr :rest, :global
  slot :inner_block, required: true

  defp composer_card(assigns) do
    ~H"""
    <div
      id={@id}
      class={[
        "flex min-w-0 flex-1 items-end gap-2 rounded-xl border border-edge bg-raised py-1.5 pr-1.5 pl-4 shadow-xs transition-shadow duration-(--o-dur-fast) focus-within:border-focus focus-within:shadow-raise",
        @class
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :placeholder, :string, required: true
  attr :class, :any, default: nil

  defp composer_field(assigns) do
    ~H"""
    <div id={@id <> "-field"} phx-update="ignore" class={["min-w-0 flex-1 self-center", @class]}>
      <div id={@id <> "-grow"} class="o-grow text-body" data-value="">
        <textarea
          id={@id <> "-input"}
          name={@name}
          rows="1"
          autocomplete="off"
          placeholder={@placeholder}
          aria-label={@placeholder}
          class="block w-full resize-none border-0 bg-transparent text-body text-ink outline-none placeholder:text-graphite focus:ring-0"
        ></textarea>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :disabled, :boolean, default: false

  defp composer_send(assigns) do
    ~H"""
    <.icon_button
      id={@id}
      type="submit"
      icon="hero-arrow-up-mini"
      label="Send"
      tone={:primary}
      disabled={@disabled}
    />
    """
  end
end
