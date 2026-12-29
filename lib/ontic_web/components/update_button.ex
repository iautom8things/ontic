defmodule OnticWeb.UpdateButton do
  @moduledoc """
  The one Update button for all of the owner's machines, bottom right on every page
  (ontic.web.shell.req.update_button).

  One tap updates every machine. The button then says how far they are, names the one that
  failed or is out of reach, and leaves once all run the build. The arrow beside it opens what
  is new, the machines and the changed release files.

  It stands under every sheet and never on the composer, the Inspector or a bar. The hook puts
  it in the first place that is free: the corner, the free row over the composer, or above that.
  """
  use OnticWeb, :live_component

  alias Ontic.Updates.Everywhere

  @id "shell-update"
  @words %{
    current: "Up to date",
    behind: "Can update",
    next: "Waiting",
    updating: "Updating",
    done: "Updated",
    offline: "Offline",
    failed: "Failed",
    asks: "Needs you",
    by_hand: "By hand"
  }
  # What the button names beside its count.
  @stuck [:failed, :asks, :by_hand, :offline]
  @again [:failed, :asks]
  @owner [:by_hand | @again]

  @doc "Puts a new state in the button of the calling page."
  @spec put(Everywhere.t()) :: :ok
  def put(state), do: send_update(__MODULE__, id: @id, update: state)

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, update: Everywhere.state(), refused: nil)}

  @impl Phoenix.LiveComponent
  # The owner approves what they saw. A state that came while the tap was on its way is
  # drawn first, and waits for a tap of its own.
  def handle_event("update", %{"seen" => seen}, %{assigns: %{update: update}} = socket) do
    if seen == seen(update),
      do: {:noreply, answered(socket, Everywhere.update_all(update))},
      else: {:noreply, assign(socket, refused: "This changed just now. Tap again.")}
  end

  def handle_event("retry", params, %{assigns: %{update: update}} = socket) do
    if Enum.any?(update.machines, &(&1.stage == :asks)) do
      handle_event("update", params, socket)
    else
      {:noreply,
       for(%{stage: :failed, name: name} <- update.machines, do: name)
       |> Enum.reduce(socket, &answered(&2, Everywhere.retry(&1)))}
    end
  end

  defp answered(socket, {:ok, state}), do: assign(socket, update: state, refused: nil)
  defp answered(socket, {:error, words}), do: assign(socket, refused: words)

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} phx-hook=".UpdatePlace" class="contents">
      <div
        :if={@update.show}
        id="update-button"
        role="status"
        data-show={@update.show}
        class={[
          "fixed right-4 bottom-4 layer-header flex overflow-hidden rounded-lg shadow-pop max-desk:right-3",
          "text-body-sm font-semibold",
          if(needs_you?(@update),
            do: "bg-turn text-on-turn",
            else: "bg-live-ink text-canvas"
          )
        ]}
      >
        <span
          :if={@update.show == :going}
          id="update-progress"
          aria-hidden="true"
          class="absolute inset-y-0 left-0 bg-ink/35 transition-all duration-(--o-dur-enter)"
          style={"width: #{percent(@update)}%"}
        >
        </span>
        <button
          :if={@update.show == :offer}
          id="update-all"
          type="button"
          phx-click="update"
          phx-value-seen={seen(@update)}
          phx-target={@myself}
          class="relative flex min-h-(--o-hit) min-w-0 cursor-pointer items-center gap-2 pr-3 pl-4 outline-none hover:bg-ink/15 focus-visible:bg-ink/25 desk:min-h-10"
        >
          <.icon name="hero-arrow-down-circle-mini" class="size-5 shrink-0" />
          <span class="grid min-w-0 text-left">
            <span class="truncate">Update to {@update.version}</span>
            <span :if={@refused} id="update-refused" class="text-caption font-medium">
              {@refused}
            </span>
          </span>
        </button>
        <p
          :if={@update.show != :offer}
          id="update-says"
          class="relative flex min-h-(--o-hit) min-w-0 items-center gap-2 py-1.5 pr-3 pl-4 desk:min-h-10"
        >
          <.spinner :if={@update.show == :going} />
          <.icon :if={@update.show == :done} name="hero-check-circle-mini" class="size-5 shrink-0" />
          <.icon
            :if={@update.show == :stopped}
            name="hero-exclamation-circle-mini"
            class="size-5 shrink-0"
          />
          <span class="grid min-w-0">
            <span class="truncate tabular-nums">{says(@update)}</span>
            <span :if={names = away(@update)} class="truncate text-caption font-medium">{names}</span>
          </span>
        </p>
        <button
          :if={again?(@update)}
          id="update-retry"
          type="button"
          phx-click="retry"
          phx-value-seen={seen(@update)}
          phx-target={@myself}
          class="relative min-h-(--o-hit) shrink-0 cursor-pointer border-l border-current/25 px-3 outline-none hover:bg-ink/15 focus-visible:bg-ink/25 desk:min-h-10"
        >
          {if stands?(@update, [:asks]), do: "Update", else: "Retry"}
        </button>
        <button
          id="update-more"
          type="button"
          aria-haspopup="dialog"
          aria-expanded="false"
          aria-controls="update-sheet"
          phx-click={open_sheet("update-sheet")}
          class="relative grid min-h-(--o-hit) w-11 shrink-0 cursor-pointer place-items-center border-l border-current/25 outline-none hover:bg-ink/15 focus-visible:bg-ink/25 desk:min-h-10 desk:w-9"
        >
          <span class="sr-only">What is new</span>
          <.icon name="hero-chevron-up-mini" class="size-5" />
        </button>
      </div>
      <.sheet
        :if={@update.show}
        id="update-sheet"
        trigger="#update-more"
        anchor="#update-button"
        follow
        width={:panel}
        role="dialog"
        aria-labelledby="update-sheet-title"
      >
        <div class="grid gap-5">
          <section class="grid gap-1.5">
            <h2 id="update-sheet-title" class="text-body font-semibold text-ink">
              {if @update.news != [], do: "New in", else: "Ontic"} {@update.version}
            </h2>
            <p :if={@update.show == :offer} id="update-restarts" class="text-body-sm text-ink-2">
              Agents stop for the restart and go on after it.
            </p>
            <ul :if={@update.news != []} class="grid gap-1 text-body-sm text-ink-2">
              <li :for={line <- @update.news}>{line}</li>
            </ul>
          </section>
          <section class="grid gap-1">
            <h3 class="text-meta font-semibold text-graphite">Machines</h3>
            <ul class="grid divide-y divide-line">
              <li :for={machine <- @update.machines} class="grid min-w-0 py-2 text-body-sm">
                <span class="flex min-w-0 items-center gap-3">
                  <span class="min-w-0 flex-1 truncate font-medium text-ink">{machine.name}</span>
                  <span class="text-caption text-graphite tabular-nums">{machine.runs}</span>
                  <span class={["w-20 shrink-0 text-right text-caption", tone(machine.stage)]}>
                    {word(machine.stage)}
                  </span>
                </span>
                <span :if={why = why(machine)} class="text-caption text-graphite">{why}</span>
              </li>
            </ul>
          </section>
          <section :if={@update.changes != []} class="grid gap-1">
            <h3 class="text-meta font-semibold text-graphite">Changed release files</h3>
            <p id="update-approves" class="text-body-sm text-ink-2">
              Updating also approves these files.
            </p>
            <div :for={change <- @update.changes} class="flex items-start gap-3">
              <ul class="grid min-w-0 flex-1 gap-0.5 font-mono text-caption text-ink-2">
                <li :for={file <- change.files} class="wrap-anywhere">{file}</li>
              </ul>
              <.link
                :if={change.compare}
                href={change.compare}
                target="_blank"
                rel="noopener noreferrer"
                class="text-meta text-ink-2 underline hover:text-ink"
              >
                Compare
              </.link>
            </div>
          </section>
        </div>
      </.sheet>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".UpdatePlace">
        const GAP = 8
        // What the button never lies on.
        const taken = "#composer, #dock-band button, #ask-pill button, #tabbar, [data-band=bottom]:not(#composer-dock)"
        const shown = r => r.width > 0 && r.height > 0
        export default {
          mounted() {
            this.queue = () => { this.frame ||= requestAnimationFrame(() => { this.frame = null; this.place() }) }
            this.watched = new WeakSet()
            this.sizes = new ResizeObserver(this.queue)
            this.tree = new MutationObserver(this.queue)
            this.tree.observe(document.body, {childList: true, subtree: true})
            for (const on of ["resize", "ontic:layers"]) window.addEventListener(on, this.queue)
            window.visualViewport?.addEventListener("resize", this.queue)
            document.getElementById("main")?.addEventListener("scroll", this.queue, {passive: true})
            this.place()
          },
          updated() { this.place() },
          destroyed() {
            this.sizes.disconnect()
            this.tree.disconnect()
            for (const on of ["resize", "ontic:layers"]) window.removeEventListener(on, this.queue)
            window.visualViewport?.removeEventListener("resize", this.queue)
            if (this.frame) cancelAnimationFrame(this.frame)
          },
          place() {
            const button = document.getElementById("update-button")
            const main = document.getElementById("main")
            if (!button || !main) return
            // Jump to latest comes and goes as they scroll a thread, so its place there is never
            // free, and this button stays where it is.
            const jump = document.querySelector(
              document.getElementById("composer") ? "#thread-return" : "#thread-return:not([inert])")
            const things = [...document.querySelectorAll(taken), ...(jump ? [jump] : [])]
            const side = document.getElementById("thread-inspector")
            for (const el of [button, main, side, ...things]) {
              if (el && !this.watched.has(el)) { this.watched.add(el); this.sizes.observe(el) }
            }
            const {width, height} = button.getBoundingClientRect()
            const view = window.visualViewport
            const floor = view ? view.offsetTop + view.height : window.innerHeight
            const edge = width => (width < 761 ? 12 : 16)
            let right = window.innerWidth - edge(window.innerWidth)
            const beside = side?.getBoundingClientRect()
            // The Inspector beside the thread keeps its corner. A sheet over the page covers the button.
            if (beside && shown(beside) && beside.left > main.getBoundingClientRect().left + width) right = beside.left - edge(window.innerWidth)
            const boxes = things.map(el => el.getBoundingClientRect()).filter(shown)
            const free = (right, bottom) => boxes.every(b =>
              b.right + GAP <= right - width || b.left - GAP >= right || b.bottom + GAP <= bottom - height || b.top >= bottom)
            const band = document.getElementById("dock-band")?.getBoundingClientRect()
            const tops = boxes.map(b => b.top).filter(top => top < floor)
            const spots = [[right, floor - edge(window.innerWidth)]]
            if (band && shown(band) && band.height >= height) {
              const end = [...document.querySelectorAll("#dock-band button")].map(el => el.getBoundingClientRect()).filter(shown)
              spots.push([Math.min(right, band.right, ...end.map(b => b.left - GAP)), band.bottom])
            }
            const at = jump?.getBoundingClientRect()
            if (at && shown(at)) spots.push([Math.min(right, at.left - GAP), Math.min(floor, at.bottom)])
            const spot = spots.find(([r, b]) => r - width > main.getBoundingClientRect().left && free(r, b)) ||
              [right, Math.min(floor, band && shown(band) ? band.top : floor, ...tops) - GAP]
            this.js().setAttribute(button, "style",
              "right: " + Math.round(window.innerWidth - spot[0]) + "px; bottom: " + Math.round(window.innerHeight - spot[1]) + "px")
          }
        }
      </script>
    </div>
    """
  end

  # What a tap approves: the build and the release files on the page.
  defp seen(%{version: version, changes: changes}),
    do: Integer.to_string(:erlang.phash2({version, changes}))

  defp needs_you?(update), do: stands?(update, @owner)
  defp again?(update), do: stands?(update, @again)

  # Whether the update is through and a machine stands in one of `stages`.
  defp stands?(%{show: show, machines: machines}, stages),
    do: show == :stopped and Enum.any?(machines, &(&1.stage in stages))

  # The machine that works now is the second of five while one is done.
  defp says(%{show: :going, done: done, total: total}),
    do: "Updating #{min(done + 1, total)} of #{total}"

  defp says(%{show: :done, version: version}), do: "All on #{version}"

  defp says(%{show: :stopped, done: done, total: total, version: version}),
    do: "#{done} of #{total} on #{version}"

  defp away(%{machines: machines}) do
    words =
      for %{name: name, stage: stage} <- machines,
          stage in @stuck,
          do: "#{name} #{String.downcase(word(stage))}"

    if words != [], do: Enum.join(words, ", ")
  end

  # A little for the one that works, so the first tap shows at once.
  defp percent(%{done: done, total: total}),
    do: round(100 * min(done + 0.4, total) / max(total, 1))

  defp why(%{stage: :offline, asked?: true, why: nil}), do: "It takes the update when it is back."
  defp why(%{why: why}), do: why

  defp word(stage), do: Map.fetch!(@words, stage)

  defp tone(stage) when stage in [:done, :current], do: "text-live-ink"
  defp tone(stage) when stage in @owner, do: "text-stuck-ink"
  defp tone(_stage), do: "text-graphite"
end
