defmodule OnticWeb.ShortcutsSheet do
  @moduledoc """
  The keyboard shortcuts on every page: #shortcut-keys, which holds the keys in force for the
  page's script (assets/js/shortcuts.js), and the sheet that lists them. The Shell hook sends it
  the keys again when the owner changes one, so every open window follows at once.
  """
  use OnticWeb, :live_component

  alias OnticWeb.Shortcuts

  # What Ontic.app's menu holds until the page tells it a key.
  @app_key "mod+shift+s"

  @doc "Draws the keys as they are now, on this page."
  def refresh, do: send_update(__MODULE__, id: "shortcut-layer", refresh: true)

  @impl Phoenix.LiveComponent
  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(Map.take(assigns, [:id, :path]))
     |> assign(
       keys: Shortcuts.keys(),
       bindings: Jason.encode!(Shortcuts.bindings()),
       groups: Shortcuts.groups(),
       fixed: Shortcuts.fixed(),
       app_key: @app_key
     )}
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <span
        id="shortcut-keys"
        phx-hook="ShortcutKeys"
        data-keys={@bindings}
        data-app-key={@app_key}
        hidden
      >
      </span>
      <%!-- In the browser's top layer, as Search is, so it opens over the annotator and an
           expanded widget too. --%>
      <dialog
        id="shortcuts-top"
        data-top-layer="shortcuts"
        phx-mounted={JS.ignore_attributes("open")}
        aria-label="Keyboard shortcuts"
        class="fixed inset-0 m-0 h-dvh max-h-none w-full max-w-none overflow-hidden bg-transparent p-0 text-ink backdrop:bg-transparent"
      >
        <.sheet
          id="shortcuts"
          desk={:drawer}
          role="dialog"
          aria-labelledby="shortcuts-heading"
          aria-modal="true"
          data-keys-dialog
          focus="#shortcuts-close"
          class="overflow-auto [&_dl>div]:flex [&_dl>div]:justify-between [&_dl>div]:gap-4 [&_dl>div]:rounded-md [&_dl>div]:px-2 [&_dl>div]:py-0.5 [&_dd]:shrink-0 [&_dd]:whitespace-nowrap max-desk:max-h-5/6 desk:inset-auto! desk:top-16! desk:left-1/2! desk:max-h-3/4 desk:w-(--o-layout-pop)! desk:-translate-x-1/2 desk:rounded-xl desk:border desk:border-line"
        >
          <div class="flex items-center justify-between gap-3">
            <h2 id="shortcuts-heading" class="text-title font-semibold text-ink">
              Keyboard shortcuts
            </h2>
            <.icon_button
              id="shortcuts-close"
              label="Close shortcuts"
              icon="hero-x-mark"
              phx-click={close_sheet("shortcuts")}
            />
          </div>
          <.button
            id="shortcuts-change"
            phx-click={close_sheet("shortcuts") |> JS.navigate(~p"/settings/shortcuts")}
            intent={:secondary}
            size="sm"
            class="mt-1 mb-2 ml-2"
          >
            Change shortcuts
          </.button>
          <section :for={{heading, actions} <- @groups} class="mb-2">
            <h3 class="px-2 py-1 text-meta font-semibold text-graphite">{heading}</h3>
            <dl class="grid gap-0.5 text-body-sm">
              <div :for={action <- actions} data-action={action.id}>
                <dt>
                  {action.label}
                  <span :if={action[:note]} class="block text-meta text-graphite">{action.note}</span>
                </dt>
                <dd><.shortcut_key key={@keys[action.id]} /></dd>
              </div>
            </dl>
          </section>
          <section class="mb-2">
            <h3 class="px-2 py-1 text-meta font-semibold text-graphite">Always the same</h3>
            <dl class="grid gap-0.5 text-body-sm">
              <div :for={row <- @fixed}>
                <dt>{row.label}</dt>
                <dd><.fixed_keys row={row} /></dd>
              </div>
            </dl>
          </section>
          <a
            id="shortcuts-default-look"
            href={@path <> "?look=default"}
            class="flex min-h-(--o-hit) items-center gap-2.5 rounded-lg border border-safe-ink bg-safe-canvas px-3 text-meta font-semibold text-safe-ink"
          >
            <.icon name="hero-swatch-mini" class="size-4" /> Open this page in the starting look
          </a>
        </.sheet>
      </dialog>
    </div>
    """
  end

  attr :row, :map, required: true

  @doc "The keys of a row that never changes: one, two, or from the first to the last."
  def fixed_keys(assigns) do
    ~H"""
    <span class="inline-flex items-center gap-1.5">
      <%= for {key, i} <- Enum.with_index(@row.keys) do %>
        <span :if={i > 0} class="text-meta text-graphite">
          {if @row[:range], do: "to", else: "or"}
        </span>
        <.shortcut_key key={key} />
      <% end %>
    </span>
    """
  end
end
