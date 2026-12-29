defmodule OnticWeb.Components.LookComponents do
  @moduledoc """
  The night look pickers (ontic.look.req.presets): `night_swatches/1`, the
  row of tiles in `OnticWeb.Preferences`, and `night_cards/1`, the Look page's
  cards with a small preview of each. Both are a radiogroup of the
  presets in `Ontic.Look.Presets`, draw each preset's own colors from its
  data through inline styles, and send `look-preset` with the key, which
  the Look hook writes as one look version with Undo on its toast.

  A pick while the page shows the day theme also turns the page to Dark
  and stores Dark in the theme cookie (the `.NightLook` hook), so the pick
  shows at once. The arrow keys move between the options; Enter or Space
  picks one.
  """
  use Phoenix.Component

  import OnticWeb.CoreComponents, only: [icon: 1]

  alias Ontic.Look.Presets

  @doc """
  The preferences group's split swatches show each preset's canvas and
  accent. They wrap at phone width to keep the full tap target. The
  active preset wears an ink ring and a check beside its name.
  """
  attr :id, :string, required: true
  attr :active, :string, default: nil, doc: "the preset the look holds, or nil when custom"

  def night_swatches(assigns) do
    assigns = assign(assigns, :presets, Enum.map(Presets.all(), &put_swatch/1))

    ~H"""
    <div class="grid gap-1.5">
      <p
        id={@id <> "-label"}
        class="flex items-baseline gap-1.5 text-meta font-semibold text-graphite"
      >
        Night look
        <span id={@id <> "-name"} class="font-regular text-ink-2">{active_name(@active)}</span>
      </p>
      <div
        id={@id}
        role="radiogroup"
        aria-labelledby={@id <> "-label"}
        phx-hook=".NightLook"
        class="flex flex-wrap gap-2.5"
      >
        <button
          :for={preset <- @presets}
          id={@id <> "-" <> preset.key}
          type="button"
          role="radio"
          aria-checked={to_string(preset.key == @active)}
          aria-label={preset.name}
          title={preset.name}
          tabindex={tabindex(preset.key, @active, @presets)}
          data-preset={preset.key}
          data-control
          phx-click="look-preset"
          phx-value-preset={preset.key}
          class={[
            "relative grid size-8 shrink-0 cursor-pointer place-items-center rounded-lg ring-1 ring-edge max-desk:size-(--o-hit)",
            "aria-checked:ring-2 aria-checked:ring-ink aria-checked:ring-offset-2 aria-checked:ring-offset-raised"
          ]}
        >
          <span
            aria-hidden="true"
            class="absolute inset-0 grid grid-cols-2 overflow-hidden rounded-lg"
          >
            <span style={"background: " <> preset.swatch.canvas}></span>
            <span style={"background: " <> preset.swatch.accent}></span>
          </span>
          <span
            :if={preset.key == @active}
            aria-hidden="true"
            class="relative grid size-4 place-items-center rounded-full bg-ink text-canvas"
          >
            <.icon name="hero-check-micro" class="size-3" />
          </span>
        </button>
      </div>
      <.night_hook />
    </div>
    """
  end

  @doc """
  The Look page's cards, 4 then 3 on the desk and 2 a row on the phone:
  each a small preview in the preset's own colors (a shelf strip, a raised
  card with ink and graphite lines, the accent's switch, and the turn
  diamond with live and stuck dots), its name and six chips. The look's
  preset carries a 2 px ink ring and a check in its preview's top right
  corner, and a long name wraps rather than meet the card's edge.
  """
  attr :id, :string, required: true
  attr :active, :string, default: nil

  def night_cards(assigns) do
    assigns = assign(assigns, :presets, Enum.map(Presets.all(), &put_swatch/1))

    ~H"""
    <div
      id={@id}
      role="radiogroup"
      aria-label="Night look"
      phx-hook=".NightLook"
      class="grid grid-cols-2 gap-3 desk:grid-cols-4"
    >
      <button
        :for={preset <- @presets}
        id={@id <> "-" <> preset.key}
        type="button"
        role="radio"
        aria-checked={to_string(preset.key == @active)}
        tabindex={tabindex(preset.key, @active, @presets)}
        data-preset={preset.key}
        data-control
        phx-click="look-preset"
        phx-value-preset={preset.key}
        class={[
          "grid min-h-(--o-hit) cursor-pointer gap-2 rounded-lg bg-canvas p-2 text-left inset-ring inset-ring-edge hover:bg-hover",
          "aria-checked:ring-2 aria-checked:ring-ink aria-checked:inset-ring-0"
        ]}
      >
        <span
          aria-hidden="true"
          class="relative flex h-16 overflow-hidden rounded-md"
          style={"background: " <> preset.swatch.canvas}
        >
          <span
            :if={preset.key == @active}
            class="absolute top-1 right-1 grid size-5 place-items-center rounded-full ring-2 ring-canvas"
            style={"background: " <> preset.swatch.accent <> "; color: " <> preset.swatch.canvas}
          >
            <.icon name="hero-check-micro" class="size-3.5" />
          </span>
          <span class="w-3 shrink-0" style={"background: " <> preset.swatch.shelf}></span>
          <span class="flex min-w-0 flex-1 flex-col justify-center gap-1.5 px-2">
            <span
              class="grid gap-1 rounded-sm px-1.5 py-1.5"
              style={"background: " <> preset.swatch.raised}
            >
              <span class="h-1 w-3/4 rounded-full" style={"background: " <> preset.swatch.ink}></span>
              <span class="h-1 w-1/2 rounded-full" style={"background: " <> preset.swatch.graphite}>
              </span>
            </span>
            <span class="flex items-center gap-1.5">
              <span
                class="flex h-2.5 w-5 items-center justify-end rounded-full px-0.5"
                style={"background: " <> preset.swatch.switch}
              >
                <span class="size-1.5 rounded-full" style={"background: " <> preset.swatch.knob}>
                </span>
              </span>
              <span class="size-2 rotate-45 rounded-xs" style={"background: " <> preset.swatch.turn}>
              </span>
              <span class="size-2 rounded-full" style={"background: " <> preset.swatch.live}></span>
              <span class="size-2 rounded-full" style={"background: " <> preset.swatch.stuck}></span>
            </span>
          </span>
        </span>
        <span class="pr-1 text-body-sm leading-tight font-semibold text-pretty text-ink">
          {preset.name}
        </span>
        <span aria-hidden="true" class="flex gap-1">
          <span
            :for={color <- chips(preset.swatch)}
            class="size-3.5 rounded-xs inset-ring inset-ring-line-strong"
            style={"background: " <> color}
          >
          </span>
        </span>
      </button>
      <.night_hook />
    </div>
    """
  end

  defp night_hook(assigns) do
    ~H"""
    <script :type={Phoenix.LiveView.ColocatedHook} name=".NightLook">
      // A night look shows only while the page is dark, so a pick made by
      // day turns the page to Dark and stores it, as the theme switch does.
      // The arrows move between the options; Enter or Space picks.
      export default {
        mounted() {
          this.el.addEventListener("click", event => {
            if (!event.target.closest("[data-preset]")) return
            const root = document.documentElement
            const dark = root.dataset.theme === "dark" ||
              (!root.dataset.theme && window.matchMedia("(prefers-color-scheme: dark)").matches)
            if (dark) return
            window.dispatchEvent(new CustomEvent("ontic:theme", {detail: {choice: "dark"}}))
          })
          this.el.addEventListener("keydown", event => {
            const step = {ArrowRight: 1, ArrowDown: 1, ArrowLeft: -1, ArrowUp: -1}[event.key]
            if (!step) return
            const options = [...this.el.querySelectorAll("[data-preset]")]
            const at = options.indexOf(document.activeElement)
            if (at < 0) return
            event.preventDefault()
            const next = options[(at + step + options.length) % options.length]
            options.forEach(option => option.tabIndex = option === next ? 0 : -1)
            next.focus()
          })
        },
      }
    </script>
    """
  end

  defp put_swatch(preset), do: Map.put(preset, :swatch, Presets.swatch(preset))

  defp chips(swatch),
    do: [swatch.canvas, swatch.raised, swatch.ink, swatch.accent, swatch.live, swatch.stuck]

  @doc "The night look's name, Custom for one no preset holds."
  def active_name(nil), do: "Custom"
  def active_name(key), do: Presets.get(key).name

  # Roving focus: the look's preset takes the tab stop, else the first.
  defp tabindex(key, active, presets) do
    stop = if Enum.any?(presets, &(&1.key == active)), do: active, else: hd(presets).key
    if key == stop, do: "0", else: "-1"
  end
end
