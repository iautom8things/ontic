defmodule OnticWeb.RailProjects do
  @moduledoc """
  Projects, the lower pane of `OnticWeb.Rail` (ontic.web.shell.req.rail_split,
  ontic.web.shell.req.rail_project_search): its head, its list and a project's row.
  The rail reads the projects and picks which ones show.
  """
  use OnticWeb, :html

  import OnticWeb.ShellComponents, only: [nav_row: 1]

  alias OnticWeb.Glyphs

  attr :projects, :map, required: true, doc: "the dock's Projects place"
  attr :empty?, :boolean, required: true
  slot :inner_block, required: true
  slot :foot, doc: "a row under the list, also while the pane is folded"

  @doc """
  The rail's lower pane: a head that never moves, with the fold, the search and New project,
  over a list that scrolls by itself. The browser owns the split, the fold and the search
  (ontic.web.shell.req.rail_split, ontic.web.shell.req.rail_project_search). app.css sizes it.
  The `foot` is part of the pane's height, so the head and the list stay where they are when it
  comes. The list keeps 64 px, close to two rows, and a pane too low for that grows.
  """
  def projects_pane(assigns) do
    ~H"""
    <section
      id="rail-projects"
      aria-label={@projects.label}
      phx-hook=".Projects"
      phx-mounted={JS.ignore_attributes(["data-finding"])}
      phx-window-keydown={JS.dispatch("ontic:projects-escape", to: "#rail-projects")}
      phx-key="Escape"
      class="group/projects relative flex min-h-min shrink-0 flex-col border-t border-line bg-shelf"
    >
      <.resize_handle
        id="rail-split-handle"
        target="rail-projects"
        axis={:y}
        var="--o-rail-projects"
        key="ontic:rail-projects"
        label="Resize Projects. Arrow keys move it, Enter resets it."
        class="group/split absolute -top-1 right-1.5 left-0 grid h-2 place-items-center in-data-[rail-projects=folded]:hidden phone-side:hidden"
      >
        <span class="h-0.75 w-9 rounded-full bg-edge group-hover/split:bg-ink group-focus-visible/split:bg-ink">
        </span>
      </.resize_handle>
      <div id="rail-projects-head" class="flex h-9 shrink-0 items-center gap-0.5 px-2.5">
        <h2 class="min-w-0 flex-1 group-data-finding/projects:hidden">
          <.button
            id="rail-projects-toggle"
            type="button"
            intent={:tertiary}
            size="xs"
            aria-expanded="true"
            aria-controls="rail-projects-list"
            phx-mounted={JS.ignore_attributes(["aria-expanded"])}
            class="group/fold w-full justify-start gap-1 px-2.5!"
          >
            <span class="min-w-0 truncate font-semibold text-graphite">{@projects.label}</span>
            <.icon
              name="hero-chevron-down-mini"
              class="size-4 -rotate-90 text-icon transition-transform duration-(--o-dur-quick) group-aria-expanded/fold:rotate-0"
            />
          </.button>
        </h2>
        <.icon_button
          id="rail-projects-search"
          icon="hero-magnifying-glass-mini"
          label="Find a project"
          title="Find a project"
          size="sm"
          class="shrink-0 group-data-finding/projects:hidden in-data-[rail-projects=folded]:hidden"
        />
        <div
          id="rail-projects-find"
          phx-update="ignore"
          class="hidden min-w-0 flex-1 items-center gap-0.5 group-data-finding/projects:flex"
        >
          <.input
            bare
            id="rail-projects-q"
            type="search"
            name="q"
            value=""
            size="sm"
            aria-label="Find a project"
            aria-controls="rail-projects-list"
            placeholder="Find a project"
            autocomplete="off"
            spellcheck="false"
            class="min-w-0 flex-1 [&::-webkit-search-cancel-button]:hidden"
          />
          <.icon_button
            id="rail-projects-close"
            icon="hero-x-mark-mini"
            label="Close search"
            title="Close search"
            size="sm"
            class="shrink-0"
          />
        </div>
        <.icon_button
          id={@projects.add.via}
          navigate={@projects.add.path}
          icon="hero-plus-mini"
          label={@projects.add.label}
          title={@projects.add.label}
          size="sm"
          class="shrink-0 in-data-[rail-projects=folded]:hidden"
        />
      </div>
      <div
        id="rail-projects-list"
        phx-hook="OnticWeb.Rail.KeepScroll"
        class="min-h-16 flex-1 basis-0 overflow-y-auto overscroll-contain px-2.5 pb-2 phone-side:flex-none in-data-[rail-projects=folded]:hidden phone-side:overflow-visible"
      >
        {render_slot(@inner_block)}
        <p :if={@empty?} class="px-2.5 py-1 text-meta text-graphite">Pinned projects show here.</p>
        <div
          id="rail-projects-none"
          phx-update="ignore"
          role="status"
          hidden
          class="flex items-center gap-2 px-2.5 py-1 text-meta text-graphite"
        >
          <p class="min-w-0 flex-1 truncate">No project matches “<span></span>”.</p>
          <.button id="rail-projects-clear" type="button" size="xs" class="shrink-0">Clear</.button>
        </div>
      </div>
      {render_slot(@foot)}
    </section>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".Projects">
      import {holder} from "@/js/search_words.js"
      // boot.js puts the kept fold on the root before the first paint.
      const FOLD = "ontic:rail-projects-fold"
      const root = document.documentElement
      const folded = () => root.dataset.railProjects === "folded"
      // What this tab looks for, null while the search is closed, and where the whole list
      // stood. Every page draws a rail of its own, so both live here.
      let query = null
      let stood = 0
      export default {
        mounted() {
          this.field = this.part("q")
          this.field.value = query || ""
          this.show()
          const taps = {
            toggle: () => this.fold(!folded()),
            search: () => { this.find(""); this.field.focus() },
            close: () => this.close(),
            clear: () => this.clear(),
          }
          this.el.addEventListener("click", e =>
            taps[e.target.closest?.("button")?.id.replace("rail-projects-", "")]?.())
          this.field.addEventListener("input", () => this.find(this.field.value))
          this.el.addEventListener("keydown", e => this.key(e))
          // Escape is the search's while it is open and holds focus (ShellComponents' .Keys leaves
          // it alone then), so it never stops the agent on the page.
          this.el.addEventListener("ontic:projects-escape", () => {
            if (query === null || !this.el.contains(document.activeElement)) return
            query ? this.clear() : this.close()
          })
        },
        updated() { this.show() },
        part(name) { return this.el.querySelector("#rail-projects-" + name) },
        rows() { return [...this.el.querySelectorAll("[data-project]")] },
        fold(on) {
          if (on) {
            root.dataset.railProjects = "folded"
            this.find(null)
          } else delete root.dataset.railProjects
          try { on ? localStorage.setItem(FOLD, "folded") : localStorage.removeItem(FOLD) } catch (_) {}
          this.show()
        },
        find(next) {
          const list = this.part("list"), was = query
          if (next && !was) stood = list.scrollTop
          query = next
          if (!next) this.field.value = ""
          this.show()
          if (next && next !== was) list.scrollTop = 0
          else if (was && !next) list.scrollTop = stood
        },
        clear() { this.find(""); this.field.focus() },
        close() { this.find(null); this.part("search").focus() },
        key(e) {
          if (query === null || e.isComposing || e.metaKey || e.ctrlKey || e.altKey) return
          const links = this.rows().filter(row => !row.hidden).map(row => row.querySelector("a"))
          const at = links.indexOf(e.target), typing = e.target === this.field
          if (e.key === "Enter" && typing) links[0]?.click()
          else if (e.key === "ArrowDown" && (typing || at >= 0)) links[at + 1]?.focus()
          else if (e.key === "ArrowUp" && at >= 0) (links[at - 1] || this.field).focus()
          else return
          e.preventDefault()
        },
        // A patch brings every row back, so this runs again after each one.
        show() {
          this.part("toggle").setAttribute("aria-expanded", String(!folded()))
          this.el.toggleAttribute("data-finding", query !== null)
          const holds = query?.trim() && holder(query)
          let left = 0
          for (const row of this.rows()) {
            // The id carries the slug, and the machine of a linked project.
            const id = row.querySelector("a").id.replace(/^(nav-projects|peer-project)-/, "")
            row.hidden = !!holds && !holds(row.querySelector("[data-name]").textContent + " " + id)
            if (!row.hidden) left++
          }
          const none = this.part("none")
          none.hidden = !holds || left > 0
          none.querySelector("span").textContent = query?.trim() || ""
        },
      }
    </script>
    """
  end

  # A project's glyph in a slot as wide as a thread's mark, so every label
  # in the rail starts on one edge.
  defp project_slot(assigns) do
    ~H"""
    <span class="grid w-(--o-av-32) shrink-0 place-items-center" aria-hidden="true">
      <Glyphs.kind_glyph kind={:project} class="size-3.5" />
    </span>
    """
  end

  attr :id, :string, required: true
  attr :path, :string, required: true
  attr :project, :any, required: true, doc: "its domain and slug"
  attr :label, :string, required: true
  attr :current, :boolean, required: true
  attr :on?, :boolean, required: true, doc: "the list is filtered to it"
  attr :filter?, :boolean, required: true, doc: "it holds the filter button"
  attr :target, :any, required: true
  slot :inner_block, doc: "its domain tag or its machine's"

  @doc """
  A pinned project's row. The open one and the one the list is filtered to hold the filter
  button between the name and the tag. It never comes with the pointer, so no row moves
  under it. A button cannot sit inside a link, so the link keeps its room and a layer with
  the link's own columns holds it.
  """
  def project_row(assigns) do
    ~H"""
    <div class="relative" data-project>
      <.nav_row navigate={@path} id={@id} current={@current} class="gap-3">
        <.project_slot />
        <span class="min-w-0 flex-1 truncate" data-name>{@label}</span>
        <span :if={@filter?} class="size-6 shrink-0" aria-hidden="true"></span>
        {render_slot(@inner_block)}
      </.nav_row>
      <div
        :if={@filter?}
        class="pointer-events-none absolute inset-0 flex items-center gap-3 px-2.5 text-body-sm font-medium"
      >
        <span class="w-(--o-av-32) shrink-0"></span>
        <span class="min-w-0 flex-1"></span>
        <.icon_button
          id={"filter-" <> @id}
          icon="hero-funnel-mini"
          label={"Show only " <> @label}
          title={if(@on?, do: "Show all threads", else: "Show only " <> @label)}
          size="xs"
          pressed={@on?}
          phx-click="filter_project"
          phx-value-project={project_value(@project)}
          phx-target={@target}
          class="pointer-events-auto shrink-0"
        />
        <span class="invisible contents" aria-hidden="true">{render_slot(@inner_block)}</span>
      </div>
    </div>
    """
  end

  @doc """
  A project goes by its domain and slug, since a linked machine can have another one of the
  same slug across the wall. In the page and the browser it reads "work:garden".
  """
  def project_value({domain, slug}), do: "#{domain}:#{slug}"

  @doc "The project that `project_value/1` names, nil for anything else."
  def project_named("work:" <> slug), do: {:work, slug}
  def project_named("personal:" <> slug), do: {:personal, slug}
  def project_named(":" <> slug), do: {nil, slug}
  def project_named(_none), do: nil
end
