defmodule OnticWeb.SettingsLive do
  @moduledoc """
  /settings (ontic.web.shell.req.settings_page): the page every setting is
  reached from. The other settings pages sit beside Preferences in the
  side nav (`OnticWeb.ShellComponents.settings_page/1`) or above it as a
  list on narrow screens. The rail's popover and the phone's More sheet
  share the same controls (`OnticWeb.Preferences`).
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents,
    only: [
      page_head: 1,
      settings_list: 1,
      settings_logout: 1,
      settings_page: 1,
      settings_section: 1
    ]

  alias Ontic.Settings
  alias Ontic.Watches.Governance
  alias OnticWeb.{LimitComponents, LinkedSettings, LinkedSettingsLive, Paths}
  alias Phoenix.LiveView.AsyncResult

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> limits_form()
     |> assign(
       zone_form: to_form(%{"zone" => Ontic.Stamp.preferences().choice || ""}),
       form_error: nil,
       kept: AsyncResult.loading(),
       deletes: Ontic.HostCatalog.snapshot().transcripts,
       framed?: Paths.framed?(),
       # A frame shows no third machine.
       machines: if(Paths.framed?(), do: [], else: LinkedSettings.machines())
     )
     |> read_kept()}
  end

  defp read_kept(socket) do
    if connected?(socket),
      do: assign_async(socket, :kept, fn -> {:ok, %{kept: Ontic.Ops.Kept.read()}} end),
      else: socket
  end

  @impl Phoenix.LiveView
  def handle_event("set_zone", %{"zone" => input}, socket) when is_binary(input) do
    zone = String.trim(input)

    if zone == "" or Ontic.Stamp.zone(zone) != nil do
      {:noreply, socket |> assign(form_error: nil) |> push_event("display-zone", %{zone: zone})}
    else
      {:noreply, assign(socket, form_error: "Choose a valid IANA time zone.")}
    end
  end

  def handle_event("pick-machine", %{"machine" => name}, socket),
    do: {:noreply, push_navigate(socket, to: LinkedSettingsLive.path(name))}

  def handle_event("set_limits", %{"limits" => inputs}, socket) when is_map(inputs) do
    changes = LimitComponents.changes(inputs, socket.assigns.limit_values)

    case Settings.put_limits(:owner, changes, socket.assigns.settings_version) do
      {:ok, _} ->
        {:noreply, socket |> limits_form() |> put_flash(:info, "Saved the limits.")}

      {:error, {:stale, _}} ->
        {:noreply,
         socket
         |> limits_form()
         |> assign(limit_error: "Settings changed. Check the current limits and try again.")}

      _ ->
        {:noreply, assign(socket, limit_error: "Enter whole numbers within the limits shown.")}
    end
  end

  defp limits_form(socket) do
    {values, version} = Settings.limits()

    assign(socket,
      limit_values: values,
      most_wakes_today: Governance.most_wakes_today(),
      limit_form: to_form(values, as: :limits),
      settings_version: version,
      limit_error: nil
    )
  end

  @impl Phoenix.LiveView
  def handle_info(_message, socket), do: {:noreply, socket}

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
      <.settings_page id="settings-page" active={@nav_active}>
        <.page_head title="Settings" />
        <LinkedSettingsLive.machine_choice machines={@machines} />
        <div class="grid max-w-(--o-layout-object) gap-5">
          <.settings_list />
          <%!-- They are about the browser, which is the other machine's. --%>
          <.settings_section :if={!@framed?} id="preferences-h" title="Preferences">
            <:help>The look shows on every device. The rest stay on this one.</:help>
            <.live_component
              module={OnticWeb.Preferences}
              id="settings-preferences"
              prefix="settings-"
              look_version={@look.version}
            />
            <.form
              id="display-zone"
              for={@zone_form}
              phx-submit="set_zone"
              phx-hook=".DisplayZone"
              class="[&_label>span]:text-ink"
            >
              <.input
                field={@zone_form[:zone]}
                label="Display time zone"
                placeholder="Use browser time zone"
                maxlength="100"
              />
              <p class="text-meta text-graphite">
                Enter a zone such as Europe/Paris, or leave blank to follow this browser. Schedules keep this machine’s time.
              </p>
              <p :if={@form_error} role="alert" class="text-meta text-stuck-ink">
                {@form_error}
              </p>
              <.button
                id="save-zone"
                type="submit"
                intent={:secondary}
                size="sm"
                class="mt-2"
                phx-disable-with="Saving"
              >
                Save time zone
              </.button>
            </.form>
            <script :type={Phoenix.LiveView.ColocatedHook} name=".DisplayZone">
              export default {
                mounted() {
                  this.handleEvent("display-zone", ({zone}) => {
                    localStorage.setItem("ontic-zone", zone)
                    location.reload()
                  })
                }
              }
            </script>
          </.settings_section>
          <.settings_section id="limits-h" title="Limits">
            <.form id="limits" for={@limit_form} phx-submit="set_limits" class="@container grid gap-4">
              <LimitComponents.limit_fields
                form={@limit_form}
                values={@limit_values}
                wakes_today={@most_wakes_today}
                error={@limit_error}
              />
            </.form>
          </.settings_section>
          <.settings_section id="servers-h" title="Local MCP servers">
            <:help>
              Check approved servers by domain, then choose which reads an agent can use.
            </:help>
            <div class="flex flex-wrap gap-2">
              <.button id="settings-servers" navigate={~p"/domains"} intent={:secondary} size="sm">
                View domains
              </.button>
              <.button id="settings-agents" navigate={~p"/agents"} intent={:tertiary} size="sm">
                Edit agents
              </.button>
            </div>
          </.settings_section>
          <.settings_section id="kept-h" title="Kept on this disk">
            <:help>
              Ontic never shortens, rewrites or deletes what your agents wrote.
            </:help>
            <.async_result :let={kept} assign={@kept}>
              <:loading>
                <p class="flex items-center gap-2 text-body-sm text-graphite">
                  <.spinner /> Reading the sizes
                </p>
              </:loading>
              <:failed>
                <p class="text-body-sm text-graphite">
                  Could not read the sizes. Open Settings again to retry.
                </p>
              </:failed>
              <OnticWeb.KeptComponents.kept id="kept" kept={kept} findings={@deletes} />
              <p :if={kept.free} id="kept-free" class="mt-2 text-meta text-graphite">
                {size_label(kept.free)} free on this disk.
              </p>
            </.async_result>
          </.settings_section>
          <.link
            navigate={~p"/updates"}
            id="settings-version"
            class="flex min-h-(--o-hit) flex-wrap items-center gap-x-2 text-meta text-graphite hover:text-ink"
          >
            <% build = Ontic.Updates.current() %> Ontic {build.version} · {build.sha} · {build.mode}
            <span :if={build.built_at}>Built {Ontic.Stamp.stamp(build.built_at)}</span>
          </.link>
          <div :if={!@framed?} class="border-t border-line pt-2 desk:px-px panel:hidden">
            <.settings_logout id="settings-list-logout" />
          </div>
        </div>
      </.settings_page>
    </Layouts.app>
    """
  end
end
