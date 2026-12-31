defmodule OnticWeb.ProjectLive.Tabs do
  @moduledoc "The strip of tabs on a project's page, here and for one on a linked machine."
  use OnticWeb, :html

  attr :tabs, :list, required: true, doc: "each as {key, label, icon, path}"
  attr :tab, :string, required: true
  attr :counts, :map, default: %{}, doc: "how much waits for the owner in a tab, by its key"

  # On the phone it stops under the page's title bar (`OnticWeb.ShellComponents.page_bar/1`).
  def strip(assigns) do
    ~H"""
    <div
      id="project-tabs"
      role="tablist"
      aria-label="Project views"
      phx-hook=".ActiveTab"
      class="o-edge-fade sticky max-desk:top-13 desk:top-0 layer-header -mx-4 mb-5 flex gap-1 overflow-x-auto border-b border-line bg-glass pl-2 backdrop-blur-lg sm:pl-4 desk:mx-0 desk:px-0"
    >
      <.link
        :for={{key, label, icon, path} <- @tabs}
        patch={path}
        role="tab"
        id={"tab-" <> key}
        aria-selected={to_string(@tab == key)}
        class={[
          "-mb-px inline-flex min-h-(--o-hit) shrink-0 items-center gap-1.5 whitespace-nowrap border-b-2 px-1.5 text-body-sm sm:px-3 font-semibold transition-colors duration-(--o-dur-fast)",
          if(@tab == key,
            do: "border-ink text-ink",
            else: "border-transparent text-graphite hover:text-ink"
          )
        ]}
      >
        <.icon name={icon} class="size-4 max-sm:hidden" /> {label}
        <span
          :if={(@counts[key] || 0) > 0}
          data-count
          class="grid min-w-5 place-items-center rounded-full bg-turn px-1.5 text-caption font-bold text-on-turn tabular-nums"
        >
          {@counts[key]}<span class="sr-only"> need you</span>
        </span>
      </.link>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".ActiveTab">
      // On the phone the strip scrolls, so bring the current tab out from
      // under the edge fade.
      export default {
        mounted() { this.reveal() },
        updated() { this.reveal() },
        reveal() {
          const tab = this.el.querySelector('[aria-selected="true"]')
          if (!tab || this.el.scrollWidth <= this.el.clientWidth) return
          const fade = parseFloat(getComputedStyle(this.el, "::after").width) || 0
          const right = tab.offsetLeft + tab.offsetWidth + fade - this.el.clientWidth
          const left = tab.offsetLeft
          if (right > this.el.scrollLeft) this.el.scrollLeft = right
          else if (left < this.el.scrollLeft) this.el.scrollLeft = left
        }
      }
    </script>
    """
  end
end
