defmodule OnticWeb.AlertsComponents do
  @moduledoc """
  Alerts on this device (ontic.web.shell.req.alerts): the sheet
  `OnticWeb.Preferences` opens from its Alerts row, and the
  colocated .Alerts hook that shows a system notification when something
  new waits on the owner or a thread gets stuck while Ontic sits in the
  background.

  The settings live in the browser, because permission to notify is per
  device anyway. assets/js/stored_drafts.js keeps them and the seen list
  twice, so a localStorage that loses its writes turns no alert off.
  The hook sends them here on mount, so every switch renders on the
  server, and each change goes back through `alerts_save`. Quiet hours
  read the browser's clock, never the server's, since their phone's night is what counts.

  The page's process pushes `alerts_attention` with the rows the domain
  focus shows and each stuck thread (`OnticWeb.Live.Shell.put_attention/2`)
  while alerts are on. The hook treats everything in the first push as
  seen, so a load never alerts. Later it alerts once per new id: the
  notification's tag and a 7-day seen list keep several
  tabs to one alert, and three or more new items within 10 seconds read
  as one "N things wait on you". What holds up an agent says so and folds
  only with its like, as "N things hold up your agents". In the macOS app, which has no web
  Notification API, the hook posts to its onticNotify bridge instead.

  A test alert shows at once, also in front and in quiet hours, and
  `alerts_tested` says what became of it, which the sheet shows beside the
  button. A system replaces an alert with the same id without a sound or a
  banner, so each test has an id of its own.
  """
  use OnticWeb, :live_component

  alias Ontic.Agents.Presence
  alias Ontic.Stamp

  @defaults %{
    "on" => false,
    "waiting" => true,
    "stuck" => true,
    "quiet" => true,
    "from" => "22:00",
    "to" => "07:00"
  }
  @permissions ~w(default granted denied unsupported)
  @switches ~w(on waiting stuck quiet)
  @results ~w(app app_taken app_listed app_refused app_failed shown held denied unsupported)
  @clock ~r/\A([01]\d|2[0-3]):[0-5]\d\z/

  @doc "The settings a device starts with."
  @spec defaults() :: map()
  def defaults, do: @defaults

  @doc """
  The settings the browser sent, each key checked: a switch reads a
  boolean, a time HH:MM, and anything else keeps its default.
  """
  @spec settings(map() | nil) :: map()
  def settings(sent) when is_map(sent) do
    Map.new(@defaults, fn {key, default} -> {key, valid(key, sent[key], default)} end)
  end

  def settings(_sent), do: @defaults

  defp valid(key, value, _default) when key in @switches and is_boolean(value), do: value

  defp valid(key, value, default) when key in ~w(from to) and is_binary(value),
    do: if(Regex.match?(@clock, value), do: value, else: default)

  defp valid(_key, _value, default), do: default

  @impl Phoenix.LiveComponent
  def mount(socket),
    do:
      {:ok,
       assign(socket,
         settings: @defaults,
         permission: "default",
         loaded?: false,
         open?: false,
         anchor: "#rail-settings",
         tested: nil
       )}

  @impl Phoenix.LiveComponent
  def handle_event("alerts_load", params, socket) do
    socket
    |> assign(loaded?: true, permission: permission(params["permission"]))
    |> put_settings(settings(params["settings"]), save: false)
    |> noreply()
  end

  # The sheet renders only while open, so no page carries it at rest.
  # On the desk it opens at the control they tapped, or over the rail's
  # Settings row when that control left with the popover it sat in.
  def handle_event("alerts_open", params, socket) do
    anchor = if params["anchor"] == "settings-alerts-open", do: "#settings-alerts-open"
    noreply(assign(socket, open?: true, anchor: anchor || "#rail-settings", tested: nil))
  end

  def handle_event("alerts_close", _params, socket), do: noreply(assign(socket, open?: false))

  # The browser's answer to the ask their tap on #alerts-on started: only
  # a yes turns alerts on, and a dismissed prompt leaves them off.
  def handle_event("alerts_permission", %{"permission" => permission}, socket) do
    socket = assign(socket, permission: permission(permission))
    on? = socket.assigns.permission == "granted"
    socket |> put_settings(%{socket.assigns.settings | "on" => on?}) |> noreply()
  end

  def handle_event("alerts_set", %{"key" => key}, socket) when key in @switches do
    settings = Map.update!(socket.assigns.settings, key, &(not &1))
    socket |> put_settings(settings) |> noreply()
  end

  def handle_event("alerts_hours", params, socket) do
    settings =
      socket.assigns.settings
      |> Map.merge(Map.take(params, ~w(from to)))
      |> settings()

    socket |> put_settings(settings) |> noreply()
  end

  def handle_event("alerts_tested", %{"result" => result} = params, socket)
      when result in @results do
    reason = if is_binary(params["reason"]), do: String.slice(params["reason"], 0, 200)
    noreply(assign(socket, tested: {result, DateTime.utc_now(), reason}))
  end

  def handle_event(_event, _params, socket), do: noreply(socket)

  defp noreply(socket), do: {:noreply, socket}

  defp permission(value) when value in @permissions, do: value
  defp permission(_value), do: "unsupported"

  # Alerts stay off until the device may show them, so a switch that
  # reads on always alerts, and the page's process starts or stops
  # sending what waits as the main switch moves.
  defp put_settings(socket, settings, opts \\ []) do
    settings =
      if socket.assigns.permission == "granted",
        do: settings,
        else: %{settings | "on" => false}

    OnticWeb.Live.Shell.put_alerts(settings["on"], socket.assigns.permission)
    socket = assign(socket, settings: settings)

    if Keyword.get(opts, :save, true),
      do: push_event(socket, "alerts_save", settings),
      else: socket
  end

  @impl Phoenix.LiveComponent
  def render(assigns) do
    assigns =
      assign(assigns,
        blocked?: assigns.permission in ~w(denied unsupported),
        on?: assigns.settings["on"]
      )

    ~H"""
    <div id={@id} phx-hook=".Alerts" phx-target={@myself} class="contents">
      <.sheet
        :if={@open?}
        id="alerts-sheet"
        close={JS.push("alerts_close", target: @myself)}
        anchor={@anchor}
        align={:start}
        follow
        detents={[:medium]}
        role="dialog"
        aria-labelledby="alerts-heading"
        class="desk:w-(--o-layout-pop)"
      >
        <div class="flex items-center justify-between gap-3">
          <h2 id="alerts-heading" class="text-title font-semibold text-ink">Alerts</h2>
          <.icon_button
            id="alerts-close"
            label="Close alerts"
            icon="hero-x-mark"
            phx-click={JS.push("alerts_close", target: @myself)}
          />
        </div>
        <div class="flex items-center justify-between gap-3">
          <div class="grid min-w-0 gap-0.5">
            <p id="alerts-on-label" class="text-body-sm font-semibold text-ink">
              Alert me on this device
            </p>
            <p id="alerts-on-help" class="text-caption text-graphite">{help(@permission)}</p>
          </div>
          <.switch
            id="alerts-on"
            on={@on?}
            label="Alert me on this device"
            disabled={@blocked?}
            data-alerts-on
            phx-click="alerts_set"
            phx-value-key="on"
            phx-target={@myself}
          />
        </div>
        <div class="grid gap-1 border-t border-line pt-2">
          <div
            :for={{key, presence} <- [{"waiting", :waiting}, {"stuck", :stuck}]}
            class="flex items-center justify-between gap-3"
          >
            <p class="text-body-sm text-ink">{Presence.word(presence)}</p>
            <.switch
              id={"alerts-" <> key}
              on={@settings[key]}
              label={Presence.word(presence)}
              disabled={not @on?}
              phx-click="alerts_set"
              phx-value-key={key}
              phx-target={@myself}
            />
          </div>
          <p :if={not @on? and not @blocked?} class="text-caption text-graphite">
            Turn on alerts for this device first.
          </p>
        </div>
        <div class="grid gap-2 border-t border-line pt-2">
          <div class="flex items-center justify-between gap-3">
            <div class="grid min-w-0 gap-0.5">
              <p class="text-body-sm font-semibold text-ink">Quiet hours</p>
              <p id="alerts-quiet-help" class="text-caption text-graphite">
                No alerts from {Stamp.wall(@settings["from"])} to {Stamp.wall(@settings["to"])}. Quiet hours follow this device’s clock.
              </p>
            </div>
            <.switch
              id="alerts-quiet"
              on={@settings["quiet"]}
              label="Quiet hours"
              phx-click="alerts_set"
              phx-value-key="quiet"
              phx-target={@myself}
            />
          </div>
          <.form
            :if={@settings["quiet"]}
            for={to_form(%{}, as: nil)}
            id="alerts-hours"
            phx-change="alerts_hours"
            phx-target={@myself}
            class="grid grid-cols-2 gap-3"
          >
            <.time_field id="alerts-from" name="from" label="From" value={@settings["from"]} up />
            <.time_field id="alerts-to" name="to" label="To" value={@settings["to"]} up />
          </.form>
        </div>
        <div class="grid justify-items-start gap-2 border-t border-line pt-3">
          <.button
            id="alerts-test"
            aria-label="Send a test alert"
            type="button"
            intent={:secondary}
            disabled={not @on?}
            class="max-desk:w-full"
          >
            Test alert
          </.button>
          <%!-- On the desk the sheet grows upwards: above the button, the line never moves it. --%>
          <p
            id="alerts-test-result"
            role="status"
            class="text-caption text-graphite empty:hidden desk:order-first"
            phx-no-format
          >{tested(@tested)}</p>
        </div>
      </.sheet>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Alerts">
        import {keepDraft, readDraft} from "@/js/stored_drafts.js"
        const KEY = "ontic.alerts"
        const SEEN = "ontic.alerts.seen"
        const WEEK = 7 * 24 * 3600 * 1000
        const BURST_MS = 10 * 1000
        const BURST = 3
        const SHOW_MS = 3000

        const bridge = () => window.webkit?.messageHandlers?.onticNotify
        const permission = () =>
          bridge() ? "granted" : ("Notification" in window ? Notification.permission : "unsupported")
        const minutes = clock => {
          const [h, m] = clock.split(":").map(Number)
          return h * 60 + m
        }

        // Quiet hours on the browser's own clock, across midnight when
        // the start is later than the end.
        export const quiet = (settings, now = new Date()) => {
          if (!settings.quiet) return false
          const at = now.getHours() * 60 + now.getMinutes()
          const from = minutes(settings.from)
          const to = minutes(settings.to)
          return from <= to ? at >= from && at < to : at >= from || at < to
        }

        export default {
          mounted() {
            this.settings = readDraft(KEY) || {}
            this.primed = false
            this.recent = {}
            this.load()
            this.handleEvent("alerts_save", settings => {
              this.settings = settings
              keepDraft(KEY, settings)
            })
            this.handleEvent("alerts_attention", ({items}) => this.attention(items))
            // The browser asks for permission only inside their tap, and the
            // switch reads off until it answers yes.
            // That switch also sits in the Preferences group, outside this
            // element, so the listener is the document's.
            this.tapped = event => {
              if (event.target.closest("[data-alerts-on]") && permission() === "default") {
                Notification.requestPermission().then(answer =>
                  this.pushEventTo(this.el, "alerts_permission", {permission: answer}))
              }
              if (event.target.closest("#alerts-test")) {
                const id = `ontic-test:${Date.now()}`
                this.notify({id, title: "Ontic", body: "Alerts from Ontic look like this.", path: location.pathname})
                  .then(became => this.pushEventTo(this.el, "alerts_tested", became))
              }
            }
            document.addEventListener("click", this.tapped)
          },
          // The server's new process knows no settings until the browser sends them again.
          reconnected() { this.load() },
          load() {
            this.pushEventTo(this.el, "alerts_load", {settings: this.settings, permission: permission()})
          },
          destroyed() {
            document.removeEventListener("click", this.tapped)
          },
          // Seen ids, pruned after a week, shared by every tab.
          seen() {
            const cutoff = Date.now() - WEEK
            const seen = readDraft(SEEN) || {}
            for (const id of Object.keys(seen)) if (seen[id] < cutoff) delete seen[id]
            return seen
          },
          attention(items) {
            const seen = this.seen()
            const fresh = items.filter(item => !(item.id in seen))
            for (const item of items) seen[item.id] = seen[item.id] || Date.now()
            if (fresh.length) keepDraft(SEEN, seen)
            // The first push is what already waited when the page loaded.
            if (!this.primed) { this.primed = true; return }
            const s = this.settings
            const away = document.hidden || !document.hasFocus()
            if (!s.on || !away || quiet(s) || permission() !== "granted") return
            const due = fresh.filter(item => s[item.kind])
            if (!due.length) return
            // What holds up an agent never goes under in a fold of what can wait.
            this.show(due.filter(item => item.holds_up), "agents", n => `${n} things hold up your agents`)
            this.show(due.filter(item => !item.holds_up), "burst", n => `${n} things wait on you`)
          },
          show(items, sort, words) {
            if (!items.length) return
            const now = Date.now()
            const recent = (this.recent[sort] || []).filter(at => now - at < BURST_MS).concat(items.map(() => now))
            this.recent[sort] = recent
            if (recent.length >= BURST) {
              // One alert of a sort a minute, the same in every tab.
              this.notify({id: `ontic-${sort}:${Math.floor(now / 60000)}`, title: words(recent.length), body: "", path: "/"})
            } else {
              for (const item of items) this.notify(item)
            }
          },
          // Resolves to what became of the alert. In the app: "app_taken", "app_listed" in
          // Notification Center alone, "app_refused", "app_failed" with the reason, or "app" from
          // an app too old to answer. In a browser: "shown", "held" when it reports no show,
          // "denied" or "unsupported".
          async notify({id, title, body, path}) {
            const app = bridge()
            if (app) {
              try {
                const answer = await app.postMessage({id, title, body, path})
                return answer ? {result: "app_" + answer.result, reason: answer.reason} : {result: "app"}
              } catch (error) {
                return {result: "app_failed", reason: String(error?.message || error)}
              }
            }
            const allowed = permission()
            if (allowed !== "granted") return {result: allowed === "unsupported" ? allowed : "denied"}
            let note
            // Chrome on Android has the class and throws when a page uses it.
            try { note = new Notification(title, {body, tag: id}) } catch (_e) { return {result: "unsupported"} }
            note.onclick = () => {
              window.focus()
              this.js().navigate(path)
              note.close()
            }
            return new Promise(done => {
              note.onshow = () => done({result: "shown"})
              note.onerror = () => done({result: "held"})
              setTimeout(() => done({result: "held"}), SHOW_MS)
            })
          }
        }
      </script>
    </div>
    """
  end

  # What became of the last test alert. The time makes a second tap show.
  defp tested(nil), do: nil

  # A Focus keeps the banner away without a word to the app.
  defp tested({"app_taken", at, _reason}), do: "macOS took it at #{Stamp.clock(at)}. " <> focus()

  defp tested({"app_listed", at, _reason}),
    do:
      "In Notification Center since #{Stamp.clock(at)}, with no banner. To get banners, turn them on in System Settings, Notifications, Ontic."

  defp tested({"app_refused", _at, _reason}),
    do:
      "Not sent. macOS does not allow alerts from Ontic. Allow them in System Settings, Notifications, Ontic."

  defp tested({"app_failed", _at, reason}),
    do: "Not sent. " <> Ontic.Reason.words(reason || "macOS gave no reason", "A test alert")

  # An app from before it answered.
  defp tested({"app", at, _reason}),
    do:
      "Handed to macOS at #{Stamp.clock(at)}. " <>
        focus() <> " Or alerts from Ontic are off in System Settings, Notifications."

  defp tested({"shown", at, _reason}),
    do:
      "Sent at #{Stamp.clock(at)}. If you see nothing, allow alerts from this browser in your system's settings, and check that Do Not Disturb is off."

  defp tested({"held", at, _reason}),
    do:
      "Not shown at #{Stamp.clock(at)}. The browser or the system held it back. Allow alerts from this browser in your system's settings."

  defp tested({permission, _at, _reason}), do: "Not sent. " <> help(permission)

  defp focus,
    do:
      "No banner? It is in Notification Center only, most likely because a Focus such as Do Not Disturb is on. Turn it off, or allow Ontic in System Settings, Focus."

  @doc "The line under the main switch, by what this device permits."
  @spec help(String.t()) :: String.t()
  def help("granted"), do: "Alerts show while Ontic is in the background."

  def help("denied"),
    do:
      "Notifications are blocked for this site. Allow them in your browser's settings, then reload."

  def help("unsupported"), do: "This browser can't show alerts."
  def help(_default), do: "Your browser asks once."
end
