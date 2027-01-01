defmodule OnticWeb.DevicesLive do
  @moduledoc """
  /settings/devices (ontic.web.shell.req.devices_page): every browser, phone and app that is signed
  in to this Ontic, with its name, when it was last seen, Rename and Remove
  (`Ontic.Accounts.Devices`).
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [page_head: 1, settings_page: 1, settings_section: 1]

  alias Ontic.Accounts.Devices
  alias Ontic.Stamp

  # A page that closes tells nobody, and "2 minutes ago" gets old.
  @again_ms to_timeout(second: 30)

  # edit: the device whose name they change. ask: whether they want to sign out here.
  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Devices.subscribe()
      again()
    end

    {:ok, socket |> assign(edit: nil, ask?: false) |> read()}
  end

  defp again, do: Process.send_after(self(), :again, @again_ms)

  defp read(socket) do
    case Devices.list() do
      {:ok, devices, unused} ->
        here = socket.assigns.current_scope.device_id
        {mine, others} = Enum.split_with(devices, &(&1.id == here))
        assign(socket, mine: mine, others: others, unused: unused, failed?: false)

      :error ->
        assign(socket, mine: [], others: [], unused: 0, failed?: true)
    end
  end

  @impl Phoenix.LiveView
  def handle_info(:devices_changed, socket), do: {:noreply, read(socket)}

  def handle_info(:again, socket) do
    again()
    {:noreply, read(socket)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_event("edit", %{"id" => id}, socket), do: {:noreply, assign(socket, edit: id)}
  def handle_event("cancel", _params, socket), do: {:noreply, assign(socket, edit: nil)}

  def handle_event("rename", %{"name" => name}, %{assigns: %{edit: "" <> id}} = socket) do
    socket = assign(socket, edit: nil)

    case Devices.rename(id, name) do
      :ok -> {:noreply, read(socket)}
      :error -> {:noreply, put_flash(socket, :error, "Ontic could not save the name. Try again.")}
    end
  end

  def handle_event("ask", _params, socket), do: {:noreply, assign(socket, ask?: true)}
  def handle_event("keep", _params, socket), do: {:noreply, assign(socket, ask?: false)}

  def handle_event("remove", %{"id" => id}, socket) do
    case Enum.find(socket.assigns.mine ++ socket.assigns.others, &(&1.id == id)) do
      nil -> {:noreply, read(socket)}
      device -> {:noreply, socket |> removed(Devices.remove(id), "Signed out #{device.name}.")}
    end
  end

  def handle_event("remove_unused", _params, socket),
    do: {:noreply, removed(socket, Devices.remove_unused(), "Ended the earlier sign-ins.")}

  def handle_event(_late, _params, socket), do: {:noreply, socket}

  defp removed(socket, :ok, words), do: socket |> read() |> put_flash(:info, words)

  defp removed(socket, :error, _words),
    do: put_flash(socket, :error, "Ontic could not sign it out. Try again.")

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
      <.settings_page id="devices-page" active={@nav_active} tab="devices">
        <.page_head crumbs={@crumbs} show_current_crumb={false} />
        <div class="grid max-w-(--o-layout-object) gap-5">
          <p class="text-body-sm text-ink-2">
            Every browser, phone and app that is signed in to this Ontic. One that you remove needs your
            password to come back.
          </p>
          <p :if={@failed?} id="devices-failed" role="status" class="text-body-sm text-ink">
            Ontic could not read its devices. Signing in still works.
          </p>
          <.settings_section :if={@mine != []} id="devices-mine" title="This device">
            <ul class="grid">
              <.device
                :for={device <- @mine}
                device={device}
                here?
                edit?={@edit == device.id}
                ask?={@ask?}
              />
            </ul>
          </.settings_section>
          <.settings_section
            :if={@others != [] or @unused > 0}
            id="devices-others"
            title={if @mine == [], do: "Signed in", else: "Other devices"}
          >
            <ul class="grid divide-y divide-line">
              <.device :for={device <- @others} device={device} edit?={@edit == device.id} />
              <li
                :if={@unused > 0}
                id="devices-unused"
                class="flex min-h-(--o-hit) flex-wrap items-center gap-x-3 gap-y-1 py-2.5"
              >
                <.icon name={Ontic.Icons.of(:time, :mini)} class="size-5 shrink-0 text-icon" />
                <div class="min-w-0 flex-1 basis-40">
                  <p class="text-body-sm font-semibold text-ink">Earlier sign-ins</p>
                  <p class="text-meta text-graphite">
                    {if @unused == 1, do: "1 sign-in", else: "#{@unused} sign-ins"} that no device used since
                    Ontic started this list.
                  </p>
                </div>
                <.button
                  id="devices-unused-remove"
                  size="sm"
                  intent={:tertiary}
                  phx-click="remove_unused"
                >
                  Remove
                </.button>
              </li>
            </ul>
          </.settings_section>
          <p
            :if={!@failed? and @others == [] and @unused == 0}
            id="devices-none"
            class="text-body-sm text-graphite"
          >
            {if @mine == [], do: "No device is signed in.", else: "No other device is signed in."}
          </p>
        </div>
      </.settings_page>
    </Layouts.app>
    """
  end

  attr :device, :map, required: true
  attr :here?, :boolean, default: false
  attr :edit?, :boolean, required: true
  attr :ask?, :boolean, default: false

  defp device(assigns) do
    ~H"""
    <li id={"device-" <> @device.id} class="grid gap-2 py-2.5">
      <form
        :if={@edit?}
        id={"device-form-" <> @device.id}
        phx-submit="rename"
        class="flex flex-wrap items-center gap-2"
      >
        <input
          type="text"
          name="name"
          id={"device-name-" <> @device.id}
          value={@device.name}
          maxlength="60"
          aria-label="Name of the device"
          autocomplete="off"
          phx-mounted={JS.focus()}
          phx-keydown="cancel"
          phx-key="Escape"
          class="min-h-(--o-control-sm) min-w-0 flex-1 basis-48 rounded-md border border-edge bg-raised px-3 text-body-sm text-ink max-desk:min-h-(--o-hit) max-desk:text-body"
        />
        <.button size="sm" type="submit">Save</.button>
        <.button size="sm" type="button" intent={:tertiary} phx-click="cancel">Cancel</.button>
      </form>
      <div :if={!@edit?} class="flex min-h-(--o-hit) flex-wrap items-center gap-x-3 gap-y-1">
        <.icon name={glyph(@device.name)} class="size-5 shrink-0 text-icon" />
        <div class="min-w-0 flex-1 basis-40">
          <p class="text-body-sm font-semibold text-ink wrap-anywhere">{@device.name}</p>
          <p class="text-meta text-graphite">
            <span :if={@here? or @device.open?}>Open now</span>
            <span :if={!@here? and !@device.open?} title={Stamp.exact(@device.last_seen_at)}>
              {seen(@device.last_seen_at)}
            </span>
          </p>
        </div>
        <div class="flex items-center gap-1 max-desk:basis-full max-desk:pl-5">
          <.button
            id={"device-rename-" <> @device.id}
            size="sm"
            intent={:tertiary}
            phx-click="edit"
            phx-value-id={@device.id}
            aria-label={"Rename " <> @device.name}
          >
            Rename
          </.button>
          <.button
            :if={!@ask?}
            id={"device-remove-" <> @device.id}
            size="sm"
            intent={:tertiary}
            phx-click={if @here?, do: "ask", else: "remove"}
            phx-value-id={@device.id}
            aria-label={"Remove " <> @device.name}
          >
            Remove
          </.button>
        </div>
      </div>
      <div :if={@ask?} id="device-ask" class="flex flex-wrap items-center gap-2 pl-8">
        <p class="min-w-0 flex-1 basis-56 text-body-sm text-ink">
          Sign out here? You need your password to come back.
        </p>
        <div class="ml-auto flex items-center gap-2">
          <.button id="device-keep" size="sm" intent={:tertiary} phx-click="keep">Cancel</.button>
          <.button
            id="device-leave"
            size="sm"
            intent={:irreversible}
            phx-click="remove"
            phx-value-id={@device.id}
          >
            Sign out
          </.button>
        </div>
      </div>
    </li>
    """
  end

  defp seen(nil), do: "Not seen yet"
  defp seen(at), do: "Last seen " <> String.replace(Stamp.ago(at), "Yesterday", "yesterday")

  defp glyph(name) do
    if name =~ ~r/phone|ipad|android/i,
      do: "hero-device-phone-mobile-mini",
      else: "hero-computer-desktop-mini"
  end
end
