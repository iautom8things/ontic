defmodule OnticWeb.Preferences do
  @moduledoc """
  This device's preferences (ontic.web.shell.req.preferences), the one
  group the rail's Settings popover, the phone's More sheet and /settings
  all draw, so the phone changes everything the desk can: Theme, Night
  look, Activity, 12-hour clock, Keep threads in place and the Alerts switch.

  Each mount takes a `prefix` for its ids, since /settings can show the
  group while the popover is open over it. They agree: the theme and
  Activity live on `html` and every open switch follows a pick
  (assets/js/app.js and the .ActivitySegment hook), and the server hands
  each mount a new mode, night look or alerts state with `refresh/1`.

  The rail uses compact rows with less help text. With `lazy` the group
  renders an empty box until its `show` event, which More
  sends as it opens, so a page carries none of its markup at rest.

  Keep threads in place writes the rail_mode cookie
  (`OnticWeb.Plugs.RailModeCookie`) from the .Preferences hook inside the
  tap, and moves the rail and /threads at once
  (`OnticWeb.Live.Shell.put_rail_mode/1`). The Alerts switch is the Alerts
  sheet's main one (`OnticWeb.AlertsComponents`).
  """
  use OnticWeb, :live_component

  import OnticWeb.ShellComponents, only: [theme_segment: 1]

  alias Ontic.Host.Editors
  alias OnticWeb.Components.LookComponents
  alias OnticWeb.Live.Shell

  @ids ~w(rail-preferences more-preferences settings-preferences)

  @doc """
  Hands every group on the calling page what moved: `mode:`, `alerts:` or
  `look_version:`. One that is not on the page takes nothing.
  """
  @spec refresh(keyword()) :: :ok
  def refresh(changes) do
    for id <- @ids, do: send_update(__MODULE__, [{:id, id}, {:refresh, true} | changes])
    :ok
  end

  @impl Phoenix.LiveComponent
  def update(%{refresh: true} = changes, socket) do
    # A send_update to a group that never mounted makes no component, and a
    # lazy one at rest keeps the state for when it opens.
    {:ok,
     socket
     |> assign(Map.take(changes, [:mode, :alerts, :look_version, :preset_at, :preferred_editor]))
     |> put_preset()
     |> put_editors()}
  end

  def update(assigns, socket) do
    {:ok,
     socket
     |> assign(Map.take(assigns, [:id, :prefix, :look_version, :on_alerts]))
     |> assign_new(:prefix, fn -> "" end)
     |> assign_new(:on_alerts, fn -> %JS{} end)
     |> assign_new(:look_version, fn -> nil end)
     |> assign_new(:shown?, fn -> assigns[:lazy] != true end)
     |> assign_new(:mode, &Shell.rail_mode/0)
     |> assign_new(:alerts, &Shell.alerts/0)
     |> put_preset()
     |> put_editors()}
  end

  # The night look the look holds, read once the group shows and again when
  # the look moves under it.
  defp put_preset(%{assigns: %{shown?: true, look_version: version} = assigns} = socket) do
    if assigns[:preset_at] == {:read, version},
      do: socket,
      else:
        assign(socket,
          preset: Ontic.Look.Presets.active(Ontic.Look.tokens()),
          preset_at: {:read, version}
        )
  end

  defp put_preset(socket), do: socket

  defp put_editors(%{assigns: %{shown?: true} = assigns} = socket) do
    editors = Map.get_lazy(assigns, :editors, &Editors.available/0)

    preferred =
      case Map.get(assigns, :preferred_editor) do
        nil ->
          editor = Editors.preferred_editor(available: editors)
          editor && editor.id

        id ->
          id
      end

    assign(socket, editors: editors, preferred_editor: preferred)
  end

  defp put_editors(socket), do: socket

  @impl Phoenix.LiveComponent
  def handle_event("show", _params, socket),
    do: {:noreply, socket |> assign(:shown?, true) |> put_preset() |> put_editors()}

  def handle_event("set_rail_mode", %{"mode" => mode}, socket) do
    Shell.put_rail_mode(mode)
    {:noreply, socket}
  end

  def handle_event("set_editor", %{"editor" => id}, socket) when is_binary(id) do
    case Editors.set_preferred(id) do
      {:ok, saved} ->
        refresh(preferred_editor: saved)
        {:noreply, assign(socket, preferred_editor: saved)}

      {:error, _reason} ->
        {:noreply, socket}
    end
  end

  @impl Phoenix.LiveComponent
  # The hook is there from the start: LiveView mounts none on an element that
  # gets its phx-hook in a later patch.
  def render(%{shown?: false} = assigns),
    do: ~H|<div id={@id} phx-hook=".Preferences" class="min-h-(--o-hit)"></div>|

  def render(assigns) do
    assigns =
      assign(assigns,
        compact: assigns.id == "rail-preferences",
        page?: assigns.id == "settings-preferences",
        editor: selected_editor(assigns.editors, assigns.preferred_editor),
        clock: Ontic.Stamp.preferences(),
        fixed?: assigns.mode == "fixed"
      )

    ~H"""
    <div
      id={@id}
      phx-hook=".Preferences"
      class={[
        "grid min-w-0 [&_[id$=night-look-label]]:text-ink",
        if(@compact, do: "gap-2.5", else: "gap-4")
      ]}
    >
      <%= if @page? do %>
        <.look prefix={@prefix} preset={@preset} />
        <.activity prefix={@prefix} compact={@compact} />
        <.clock prefix={@prefix} clock={@clock} />
      <% else %>
        <.alerts prefix={@prefix} compact={@compact} alerts={@alerts} on_alerts={@on_alerts} />
        <.activity prefix={@prefix} compact={@compact} />
      <% end %>
      <.preference label="Keep threads in place">
        <:help :if={!@compact}>
          Rows hold their place while agents work. Off brings what needs you to the top.
        </:help>
        <.switch
          id={@prefix <> "rail-mode-toggle"}
          on={@fixed?}
          label="Keep threads in place"
          data-mode={if(@fixed?, do: "flow", else: "fixed")}
          phx-click={
            JS.push("set_rail_mode",
              value: %{mode: if(@fixed?, do: "flow", else: "fixed")},
              target: @myself
            )
          }
        />
      </.preference>
      <%= if @page? do %>
        <.alerts prefix={@prefix} compact={@compact} alerts={@alerts} on_alerts={@on_alerts} />
      <% else %>
        <.appearance prefix={@prefix} compact={@compact} preset={@preset} clock={@clock} />
      <% end %>
      <div :if={@editor} class="grid min-w-0 gap-1.5">
        <p class="text-meta font-semibold text-ink">Open in editor</p>
        <.menu id={@prefix <> "editor-menu"} label="Preferred editor" class="min-w-0">
          <:trigger
            label={"Preferred editor, " <> @editor.label}
            chevron="hero-chevron-down-micro"
            class="flex min-h-(--o-control-sm) w-full min-w-0 items-center gap-2 rounded-md border border-edge bg-raised px-3 text-left text-meta text-ink hover:bg-hover max-desk:min-h-12 max-desk:text-body"
          >
            <.icon name={editor_icon(@editor)} class="size-4 shrink-0 text-icon" />
            <span class="min-w-0 flex-1 truncate">{@editor.label}</span>
          </:trigger>
          <:item
            :for={editor <- @editors}
            id={@prefix <> "editor-" <> editor.id}
            icon={editor_icon(editor)}
            checked={editor.id == @preferred_editor}
            on_pick={JS.push("set_editor", value: %{editor: editor.id}, target: @myself)}
          >
            {editor.label}
          </:item>
        </.menu>
        <p :if={!@compact} class="text-caption text-graphite">
          Opens folders and diffs on this machine.
        </p>
      </div>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Preferences">
        // Keep threads in place lives in the rail_mode cookie, which the
        // server reads on each page load. A tap on the switch writes it.
        // Opening Appearance makes the group taller, so the popover around
        // it takes its place again.
        export default {
          mounted() {
            this.sizes = new ResizeObserver(() => {
              this.el.closest("[data-follow]")?.dispatchEvent(new CustomEvent("overlay:layout"))
            })
            this.sizes.observe(this.el)
            this.el.addEventListener("click", event => {
              const clock = event.target.closest("[data-clock]")
              if (clock) {
                localStorage.setItem("ontic-clock", clock.dataset.clock)
                location.reload()
                return
              }
              const toggle = event.target.closest("[id$=rail-mode-toggle]")
              if (!toggle) return
              document.cookie = `rail_mode=${toggle.dataset.mode}; path=/; max-age=31536000; samesite=lax`
            })
          },
          destroyed() { this.sizes.disconnect() },
        }
      </script>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".ActivitySegment">
        // Owns the Activity choice in the browser, as ThemeSegment owns the
        // theme: a pick writes html's data-activity at once and the
        // activity cookie for the next page load, and every open switch
        // follows it.
        export default {
          mounted() {
            this.sync()
            this.follow = () => this.sync()
            window.addEventListener("ontic:activity-changed", this.follow)
            this.el.addEventListener("click", event => {
              const button = event.target.closest("[data-value]")
              if (!button) return
              document.documentElement.dataset.activity = button.dataset.value
              document.cookie = `activity=${button.dataset.value}; path=/; max-age=31536000; samesite=lax`
              window.dispatchEvent(new CustomEvent("ontic:activity-changed"))
            })
          },
          destroyed() {
            window.removeEventListener("ontic:activity-changed", this.follow)
          },
          sync() {
            const current = document.documentElement.dataset.activity || "quiet"
            this.el.querySelectorAll("[data-value]").forEach(button => {
              const lit = button.dataset.value === current
              button.setAttribute("aria-checked", String(lit))
              button.dataset.state = lit ? "lit" : "unlit"
            })
          },
        }
      </script>
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :compact, :boolean, required: true
  attr :preset, :string, required: true
  attr :clock, :map, required: true

  # What is set once and rarely again: one row that names the choices and
  # opens in place to change them.
  defp appearance(assigns) do
    ~H"""
    <div>
      <button
        id={@prefix <> "appearance"}
        type="button"
        aria-expanded="false"
        aria-controls={@prefix <> "appearance-choices"}
        phx-click={
          JS.toggle(to: "#" <> @prefix <> "appearance-choices", display: "grid")
          |> JS.toggle_attribute({"aria-expanded", "true", "false"})
        }
        class="group flex min-h-(--o-control-sm) w-full cursor-pointer items-center gap-3 text-left text-meta max-desk:min-h-(--o-hit)"
      >
        <span class="font-semibold text-ink">Appearance</span>
        <span class="min-w-0 flex-1 truncate text-right text-ink-2">
          <span class="hidden theme-system:inline">System</span>
          <span class="hidden theme-light:inline">Light</span>
          <span class="hidden theme-dark:inline">Dark</span>
          · {LookComponents.active_name(@preset)} · {if @clock.twelve?, do: "12-hour", else: "24-hour"}
        </span>
        <.icon
          name="hero-chevron-down-micro"
          class="size-4 shrink-0 text-icon group-aria-expanded:rotate-180"
        />
      </button>
      <div
        id={@prefix <> "appearance-choices"}
        class={["hidden min-w-0 pt-2", if(@compact, do: "gap-2.5", else: "gap-4")]}
      >
        <.look prefix={@prefix} preset={@preset} />
        <.clock prefix={@prefix} clock={@clock} />
      </div>
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :preset, :string, required: true

  defp look(assigns) do
    ~H"""
    <div class="grid gap-1.5">
      <p class="text-meta font-semibold text-ink">Theme</p>
      <.theme_segment id={@prefix <> "theme-segment"} />
    </div>
    <LookComponents.night_swatches id={@prefix <> "night-look"} active={@preset} />
    """
  end

  attr :prefix, :string, required: true
  attr :clock, :map, required: true

  defp clock(assigns) do
    ~H"""
    <.preference label="12-hour clock">
      <:help>
        {@clock.zone || Ontic.Ops.LocalZone.name()} · {Ontic.Stamp.clock(DateTime.utc_now())}
      </:help>
      <.switch
        id={@prefix <> "clock-toggle"}
        label="12-hour clock"
        on={@clock.twelve?}
        data-clock={if @clock.twelve?, do: "24", else: "12"}
      />
    </.preference>
    """
  end

  attr :prefix, :string, required: true
  attr :compact, :boolean, required: true

  defp activity(assigns) do
    assigns =
      assign(assigns,
        activity: [
          %{value: "all", label: "All", icon: "hero-bars-3-micro"},
          %{value: "quiet", label: "Quiet", icon: "hero-bars-2-micro"},
          %{value: "zen", label: "Zen", icon: "hero-minus-micro"}
        ]
      )

    ~H"""
    <div class="grid gap-1.5">
      <p class="text-meta font-semibold text-ink">Activity</p>
      <.segmented
        id={@prefix <> "activity-segment"}
        label="Activity"
        options={@activity}
        hook="OnticWeb.Preferences.ActivitySegment"
        size="sm"
        class={activity_lit()}
      />
      <p :if={!@compact} class="text-caption text-graphite">
        Quiet folds routine reads and searches. Zen hides each turn's work.
      </p>
    </div>
    """
  end

  attr :prefix, :string, required: true
  attr :compact, :boolean, required: true
  attr :alerts, :map, required: true
  attr :on_alerts, :any, required: true

  defp alerts(assigns) do
    assigns = assign(assigns, blocked?: assigns.alerts.permission in ~w(denied unsupported))

    ~H"""
    <div class="grid justify-items-start gap-1">
      <.preference label="Alert me on this device" class="w-full">
        <:help :if={!@compact or @blocked?}>
          {OnticWeb.AlertsComponents.help(@alerts.permission)}
        </:help>
        <.switch
          id={@prefix <> "alerts-switch"}
          on={@alerts.on?}
          label="Alert me on this device"
          disabled={@blocked?}
          data-alerts-on
          phx-click="alerts_set"
          phx-value-key="on"
          phx-target="#alerts"
        />
      </.preference>
      <.button
        id={@prefix <> "alerts-open"}
        type="button"
        intent={:secondary}
        size="sm"
        aria-haspopup="dialog"
        phx-click={
          JS.push(@on_alerts, "alerts_open",
            value: %{anchor: @prefix <> "alerts-open"},
            target: "#alerts"
          )
        }
      >
        Choose alerts and quiet hours
      </.button>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :class, :any, default: nil
  slot :help
  slot :inner_block, required: true

  # A switch with its name and one line on what it does.
  defp preference(assigns) do
    ~H"""
    <div class={["flex items-center justify-between gap-3", @class]}>
      <div class="grid min-w-0 gap-0.5">
        <p class="text-meta font-semibold text-ink">{@label}</p>
        <p :if={@help != []} class="text-caption text-graphite">{render_slot(@help)}</p>
      </div>
      {render_slot(@inner_block)}
    </div>
    """
  end

  defp selected_editor(editors, id) do
    Enum.find(editors, &(&1.id == id)) || List.first(editors)
  end

  defp editor_icon(%{kind: :terminal}), do: "hero-command-line-micro"
  defp editor_icon(%{kind: :finder}), do: "hero-folder-open-micro"
  defp editor_icon(_), do: "hero-code-bracket-micro"

  # The Activity switch lights from html's data-activity, which the cookie
  # sets on first paint (OnticWeb.Plugs.ActivityCookie), before its hook
  # has set aria-checked.
  defp activity_lit,
    do: [
      "[[data-activity=all]_&_[data-value=all]]:bg-ink",
      "[[data-activity=all]_&_[data-value=all]]:text-canvas",
      "[[data-activity=all]_&_[data-value=all]]:shadow-xs",
      "[[data-activity=quiet]_&_[data-value=quiet]]:bg-ink",
      "[[data-activity=quiet]_&_[data-value=quiet]]:text-canvas",
      "[[data-activity=quiet]_&_[data-value=quiet]]:shadow-xs",
      "[[data-activity=zen]_&_[data-value=zen]]:bg-ink",
      "[[data-activity=zen]_&_[data-value=zen]]:text-canvas",
      "[[data-activity=zen]_&_[data-value=zen]]:shadow-xs"
    ]
end
