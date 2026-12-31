defmodule OnticWeb.ShortcutsLive do
  @moduledoc """
  /settings/shortcuts (ontic.web.shell.req.shortcuts_page): every keyboard shortcut with its key
  and a way to change it. The keys are saved on this Ontic (OnticWeb.Shortcuts), so every
  browser and Ontic.app on it share them.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [page_head: 1, settings_page: 1, settings_section: 1]
  import OnticWeb.ShortcutsSheet, only: [fixed_keys: 1]

  alias OnticWeb.Shortcuts

  # edit: the action whose key they change, with the key they pressed and why it can't be it.
  @impl Phoenix.LiveView
  def mount(_params, _session, socket), do: {:ok, socket |> assign(edit: nil) |> read()}

  defp read(socket) do
    assign(socket,
      keys: Shortcuts.keys(),
      groups: Shortcuts.groups(),
      fixed: Shortcuts.fixed()
    )
  end

  @impl Phoenix.LiveView
  def handle_info(:shortcuts_changed, socket), do: {:noreply, read(socket)}
  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_event("change", %{"id" => id}, socket),
    do: {:noreply, assign(socket, edit: %{id: id, key: nil, why: nil, other: nil, swap?: false})}

  def handle_event("cancel", _params, socket), do: {:noreply, assign(socket, edit: nil)}

  def handle_event("pressed", %{"key" => key}, %{assigns: %{edit: %{id: id}}} = socket)
      when is_binary(key) and byte_size(key) < 60,
      do: {:noreply, answer(socket, id, key, Shortcuts.change(id, key))}

  def handle_event("swap", _params, %{assigns: %{edit: %{id: id, key: key}}} = socket)
      when is_binary(key),
      do: {:noreply, answer(socket, id, key, Shortcuts.change(id, key, true))}

  def handle_event("reset", %{"id" => id}, socket) do
    case Enum.find(Shortcuts.actions(), &(&1.id == id)) do
      nil -> {:noreply, socket}
      action -> {:noreply, answer(socket, id, action.key, Shortcuts.reset(id))}
    end
  end

  def handle_event("reset_all", _params, socket),
    do: {:noreply, answer(socket, nil, nil, Shortcuts.reset_all())}

  # A press that came after the change ended.
  def handle_event(event, _params, socket) when event in ~w(pressed swap), do: {:noreply, socket}

  defp answer(socket, id, key, result) do
    edit = %{id: id, key: key, why: nil, other: nil, swap?: false}

    case result do
      :ok ->
        socket |> assign(edit: nil) |> read()

      {:refused, why} ->
        assign(socket, edit: %{edit | why: why})

      {:taken, other, swap?} ->
        assign(socket, edit: %{edit | other: other, swap?: swap?})

      {:error, _why} ->
        socket
        |> assign(edit: nil)
        |> read()
        |> put_flash(:error, "Could not save the shortcut. Try again.")
    end
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.settings_page id="shortcuts-page" active={@nav_active} tab="shortcuts">
        <.page_head crumbs={@crumbs} show_current_crumb={false} />
        <div class="grid max-w-(--o-layout-object) gap-5">
          <div class="flex flex-wrap items-center justify-between gap-3">
            <p class="min-w-0 flex-1 basis-64 text-body-sm text-ink-2">
              A key with <.shortcut_key key="mod" />
              also works while you type. Your changes hold in every
              browser and in the Mac app on this Ontic.
            </p>
            <.button
              :if={Enum.any?(@groups, fn {_, actions} -> Enum.any?(actions, &own?(&1, @keys)) end)}
              id="shortcuts-reset-all"
              phx-click="reset_all"
              intent={:secondary}
              size="sm"
            >
              Reset all
            </.button>
          </div>
          <.settings_section
            :for={{heading, actions} <- @groups}
            id={"shortcuts-" <> (heading |> String.downcase() |> String.replace(" ", "-"))}
            title={heading}
          >
            <ul class="grid divide-y divide-line">
              <.row
                :for={action <- actions}
                action={action}
                key={@keys[action.id]}
                changed?={own?(action, @keys)}
                edit={if @edit && @edit.id == action.id, do: @edit}
              />
            </ul>
          </.settings_section>
          <.settings_section id="shortcuts-fixed" title="Always the same">
            <:help>
              Ontic needs these as they are, or your browser and the Mac app own them.
            </:help>
            <ul class="grid divide-y divide-line">
              <li :for={row <- @fixed} class="flex min-h-(--o-hit) items-center gap-3 py-1.5">
                <span class="min-w-0 flex-1 text-body-sm text-ink">{row.label}</span>
                <.fixed_keys row={row} />
              </li>
            </ul>
          </.settings_section>
        </div>
      </.settings_page>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Recorder">
        import {keyOf, mac, record} from "@/js/shortcuts.js"
        // Takes the next press, or two after a key that starts a pair. Tab and a click elsewhere
        // leave it, and Escape gives up.
        export default {
          mounted() {
            let first = null
            record(e => {
              const key = keyOf(e)
              if (key === "tab" || key === "shift+tab") return false
              if (e.repeat) return
              if (key === "escape") return this.pushEvent("cancel", {})
              if (!key) {
                if (mac() && e.ctrlKey && e.key !== "Control") this.pushEvent("pressed", {key: "control"})
                return
              }
              if (!first && (key === "g" || key === "]")) {
                first = key
                this.el.querySelector("[data-words]").textContent = "Press the second key after " + key
                return
              }
              this.pushEvent("pressed", {key: first ? first + " " + key : key})
              first = null
            })
            this.el.addEventListener("focusout", e => {
              // A button of this page says itself what comes next, and the answer to a press takes
              // this away with the focus on it.
              if (e.relatedTarget?.closest("#shortcuts-page [phx-click]")) return
              setTimeout(() => {
                if (this.el.isConnected && document.activeElement !== this.el) this.pushEvent("cancel", {})
              })
            })
            this.el.focus()
          },
          destroyed() {
            record(null)
            const button = document.getElementById("shortcut-change-" + this.el.dataset.action)
            if (!document.activeElement || document.activeElement === document.body) button?.focus({preventScroll: true})
          },
        }
      </script>
    </Layouts.app>
    """
  end

  defp own?(action, keys), do: keys[action.id] != action.key

  attr :action, :map, required: true
  attr :key, :string, required: true
  attr :changed?, :boolean, required: true
  attr :edit, :map, required: true

  defp row(assigns) do
    ~H"""
    <li id={"shortcut-" <> @action.id} class="grid gap-2 py-1.5">
      <div class="flex min-h-(--o-hit) flex-wrap items-center gap-x-3 gap-y-1">
        <span class="min-w-0 flex-1 basis-40 text-body-sm text-ink">
          {@action.label}
          <span :if={@action[:note]} class="block text-meta text-graphite">{@action.note}</span>
        </span>
        <%= if @edit && !@edit.other do %>
          <span
            id={"shortcut-recorder-" <> @action.id}
            phx-hook=".Recorder"
            data-action={@action.id}
            tabindex="0"
            role="group"
            aria-label={"New key for " <> @action.label}
            class="inline-flex min-h-(--o-control-sm) items-center rounded-lg border border-edge bg-well px-3 text-meta text-ink"
          >
            <span data-words phx-update="ignore" id={"shortcut-words-" <> @action.id}>
              Press the new keys
            </span>
          </span>
          <.button id="shortcut-cancel" phx-click="cancel" intent={:tertiary} size="sm">
            Cancel
          </.button>
        <% else %>
          <.shortcut_key key={@key} />
          <.button
            :if={!@edit}
            id={"shortcut-change-" <> @action.id}
            phx-click="change"
            phx-value-id={@action.id}
            intent={:secondary}
            size="sm"
            aria-label={"Change the key for " <> @action.label}
          >
            Change
          </.button>
          <.button
            :if={@changed? && !@edit}
            id={"shortcut-reset-" <> @action.id}
            phx-click="reset"
            phx-value-id={@action.id}
            intent={:tertiary}
            size="sm"
            aria-label={"Reset the key for " <> @action.label}
          >
            Reset
          </.button>
        <% end %>
      </div>
      <p
        :if={@edit && @edit.why}
        role="alert"
        class="rounded-lg border border-line px-3 py-2 text-body-sm text-ink"
      >
        <.shortcut_key key={@edit.key} /> {@edit.why}. Press another one.
      </p>
      <div
        :if={@edit && @edit.other}
        role="alert"
        class="flex flex-wrap items-center gap-x-3 gap-y-2 rounded-lg border border-line px-3 py-2"
      >
        <p class="min-w-0 flex-1 basis-56 text-body-sm text-ink">
          <.shortcut_key key={@edit.key} /> belongs to “{@edit.other.label}”.
          <%= if @edit.swap? do %>
            Swap them, and that one gets <.shortcut_key key={@key} />.
          <% else %>
            That one must work while you type, so it can't take <.shortcut_key key={@key} />.
          <% end %>
        </p>
        <.button :if={@edit.swap?} id="shortcut-swap" phx-click="swap" intent={:secondary} size="sm">
          Swap
        </.button>
        <.button id="shortcut-cancel" phx-click="cancel" intent={:tertiary} size="sm">
          Cancel
        </.button>
      </div>
    </li>
    """
  end
end
