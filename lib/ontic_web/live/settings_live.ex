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
    only: [lamp: 1, page_head: 1, settings_list: 1, settings_logout: 1, settings_page: 1]

  alias Ontic.{Events, Settings}
  alias Ontic.Settings.Schema
  alias Ontic.Watches.Governance
  alias OnticWeb.Components.EventComponents
  alias OnticWeb.Nav
  alias Phoenix.LiveView.AsyncResult

  @groups [
    {"concurrency", "Concurrency",
     [
       {:helper_cap, "Helpers per session before logging"},
       {:helper_max, "Maximum helpers per session"},
       {:council_max, "Maximum members per council"},
       {:thread_open_cap, "Threads opened per session before logging"},
       {:worker_cap, "Workers running at once"}
     ]},
    {"automation", "Automation",
     [
       {:watch_per_target_cap, "Watches per chat, thread or worker"},
       {:watch_daily_cap, "Watch wakes a day per chat, thread or worker"},
       {:house_daily_cap, "House model runs per day"}
     ]},
    {"storage", "Sessions and storage",
     [
       {:session_idle_minutes, "End idle sessions after (minutes)"},
       {:session_hang_minutes, "Stop unresponsive turns after (minutes)"},
       {:outbox_max_queued, "Queued messages per machine"}
     ]}
  ]

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> limits_form()
     |> assign(
       zone_form: to_form(%{"zone" => Ontic.Stamp.preferences().choice || ""}),
       form_error: nil,
       services: AsyncResult.loading(),
       told: [],
       kept: AsyncResult.loading(),
       deletes: Ontic.HostCatalog.snapshot().transcripts
     )
     |> read_services()
     |> read_kept()}
  end

  # An adapter may ask another program for its logins, so the page does not wait for them.
  defp read_services(socket) do
    if connected?(socket) and Events.shown?(),
      do:
        socket
        |> assign(told: Events.told_here())
        |> assign_async(:services, fn -> {:ok, %{services: Events.services()}} end),
      else: socket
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

  # The logins stand as they were read, so one tap asks no service again.
  def handle_event("toggle_service", %{"provider" => provider, "at" => at}, socket) do
    with %{ok?: true, result: services} <- socket.assigns.services,
         %{logins: logins} <- Enum.find(services, &(&1.provider == provider)),
         {at, ""} <- Integer.parse(at),
         %{workspace: "" <> _} = login <- Enum.at(logins, at) do
      login = toggle(provider, login)

      services =
        for service <- services do
          if service.provider == provider,
            do: %{service | logins: List.replace_at(logins, at, login)},
            else: service
        end

      {:noreply, assign(socket, services: AsyncResult.ok(services), told: Events.told_here())}
    else
      _none -> {:noreply, socket}
    end
  end

  def handle_event("toggle_direct", %{"id" => id}, socket) do
    source = Enum.find(socket.assigns.told, &(&1.id == id))

    if source && Events.direct?(source),
      do: :ok = Events.include_direct(id, not source.include_direct)

    {:noreply, assign(socket, told: Events.told_here())}
  end

  def handle_event("toggle_outside_text", %{"id" => id}, socket) do
    if source = Enum.find(socket.assigns.told, &(&1.id == id)),
      do: :ok = Events.tell_outside_text(id, not source.outside_text)

    {:noreply, assign(socket, told: Events.told_here())}
  end

  def handle_event("set_limits", %{"limits" => inputs}, socket) when is_map(inputs) do
    changes =
      for {key, _} <- Schema.limits(),
          value <- [parse_limit(inputs[key])],
          value != socket.assigns.limit_values[key],
          into: %{},
          do: {key, value}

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

  defp toggle(provider, %{source_id: nil} = login) do
    {:ok, source} = Events.connect(provider, login, login.domain)
    %{login | source_id: source.id}
  end

  defp toggle(_provider, login) do
    :ok = Events.disconnect(login.source_id)
    %{login | source_id: nil}
  end

  # A limit's range in words, never its raw integer bounds: "Up to 500",
  # or "1 or more" where only a machine caps it: Postgres's integer, or the
  # longest timer Erlang sets, in minutes.
  @machine_bounds [2_147_483_647, div(4_294_967_295, 60_000)]

  defp range_words(0.._//_), do: "0 is no limit"
  defp range_words(first..last//_) when last in @machine_bounds, do: "#{first} or more"
  defp range_words(_first..last//_), do: "Up to #{bound(last)}"

  defp bound(value), do: String.replace(Integer.to_string(value), ~r/\B(?=(\d{3})+$)/, ",")

  defp parse_limit(input) when is_binary(input) do
    case Integer.parse(input) do
      {value, ""} -> value
      _ -> nil
    end
  end

  defp parse_limit(_), do: nil

  defp limits_form(socket) do
    head = Settings.current(:workspace)
    saved = if head, do: Settings.Revision.public_values(head), else: %{}

    values =
      Map.new(Schema.limits(), fn {key, _range} ->
        {key, saved[key] || Settings.default_limit(String.to_existing_atom(key))}
      end)

    assign(socket,
      groups: @groups,
      limit_values: values,
      most_wakes_today: Governance.most_wakes_today(),
      limit_form: to_form(values, as: :limits),
      settings_version: (head && head.version) || 0,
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
        <div class="grid max-w-(--o-layout-object) gap-5">
          <.settings_list />
          <.settings_section id="preferences-h" title="Preferences">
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
              <fieldset
                :for={{id, title, fields} <- @groups}
                id={"limits-#{id}"}
                class="min-w-0 border-t border-line"
              >
                <legend class="pr-2 text-meta font-semibold text-graphite">{title}</legend>
                <p :if={id == "concurrency"} class="mt-1 text-meta text-graphite">
                  Ontic logs extra helpers and threads without stopping the session.
                  Agents can't exceed the helper or council maximum. Council members count as helpers.
                  Extra workers wait in the queue.
                </p>
                <p :if={id == "automation"} class="mt-1 text-meta text-graphite">
                  Ontic logs extra watches. Repeating watches pause at the daily wake limit.
                  They check again within five minutes. The count resets at local midnight.
                </p>
                <div class="mt-3 grid items-end gap-3 @sm:grid-cols-2">
                  <%= for {key, label} <- fields do %>
                    <% range = Map.fetch!(Schema.limits(), Atom.to_string(key)) %>
                    <div class="min-w-0">
                      <.input
                        field={@limit_form[key]}
                        label={label}
                        type="number"
                        min={range.first}
                        max={range.last}
                        aria-describedby={"range-#{key}"}
                        required
                      />
                      <p id={"range-#{key}"} class="text-meta text-graphite">
                        {range_words(range)}<span
                          :if={key == :watch_daily_cap}
                          id="wakes-today"
                        >. Most today: {@most_wakes_today}</span>
                      </p>
                    </div>
                  <% end %>
                </div>
              </fieldset>
              <div :if={@limit_error} role="alert">
                <.field_error>{@limit_error}</.field_error>
              </div>
              <.button
                id="save-limits"
                type="submit"
                intent={:secondary}
                size="sm"
                class="justify-self-start"
                phx-disable-with="Saving"
              >
                Save limits
              </.button>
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
          <.settings_section :if={Events.shown?()} id="services-h" title="Services">
            <:help>
              What happens in a connected service can wake an agent, such as a new issue. Off, Ontic
              reads nothing there and its subscriptions wait.
            </:help>
            <.async_result :let={services} assign={@services}>
              <:loading>
                <p class="flex items-center gap-2 text-body-sm text-graphite">
                  <.spinner /> Looking for logins
                </p>
              </:loading>
              <:failed>
                <p id="services-failed" class="text-body-sm text-graphite">
                  Could not read the logins on this machine. Open Settings again to retry.
                </p>
              </:failed>
              <ul id="services" class="grid gap-3">
                <li
                  :for={service <- services}
                  id={"service-" <> service.provider}
                  class="grid min-w-0 gap-1"
                >
                  <span class="font-semibold text-ink">{EventComponents.service(service)}</span>
                  <span
                    :for={{login, i} <- Enum.with_index(service.logins)}
                    class="flex min-w-0 items-center gap-3"
                  >
                    <span class="flex min-w-0 flex-1 flex-wrap items-center gap-x-2 gap-y-1 text-body-sm text-ink-2">
                      <span :if={login.workspace} class="min-w-0 wrap-anywhere">
                        {login.workspace}, as {login.login}
                      </span>
                      <.domain_tag domain={login.domain} />
                      <.lamp
                        :if={login.error}
                        kind="stuck"
                        variant={:text}
                        class="min-w-0 shrink! whitespace-normal!"
                      >
                        {login.error}
                      </.lamp>
                    </span>
                    <.switch
                      :if={login.workspace}
                      id={"service-switch-#{service.provider}-#{i}"}
                      on={login.source_id != nil}
                      label={"Connect #{EventComponents.service(service)}, #{login.workspace}"}
                      phx-click="toggle_service"
                      phx-value-provider={service.provider}
                      phx-value-at={i}
                    />
                  </span>
                  <span :if={service.logins == []} class="text-body-sm text-graphite">
                    No login on this machine yet.
                  </span>
                </li>
              </ul>
            </.async_result>
            <div
              :if={Enum.any?(@told, &Events.direct?/1)}
              id="include-direct"
              class="grid gap-2 border-t border-line pt-4"
            >
              <h3 class="text-body-sm font-semibold text-ink">Include DMs</h3>
              <p class="text-meta text-graphite">
                On, a watch that you make may follow all your direct and group messages, also for an
                agent on a linked machine. The ten that spoke last
                are read each minute and the others in turns, so with 200 of them news can take 20
                minutes. Off, nothing new is read and what waits
                on this machine is dropped.
              </p>
              <span
                :for={source <- Enum.filter(@told, &Events.direct?/1)}
                class="flex min-w-0 items-center gap-3"
              >
                <span class="min-w-0 flex-1 text-body-sm text-ink-2 wrap-anywhere">
                  {EventComponents.service(source)}, {source.workspace}, as {source.login}
                </span>
                <.switch
                  id={"include-direct-" <> source.id}
                  on={source.include_direct}
                  label={"Include DMs of #{EventComponents.service(source)}, #{source.workspace}, as #{source.login}"}
                  phx-click="toggle_direct"
                  phx-value-id={source.id}
                />
              </span>
            </div>
            <div :if={@told != []} id="outside-text" class="grid gap-2 border-t border-line pt-4">
              <h3 class="text-body-sm font-semibold text-ink">Text from outside authors</h3>
              <p class="text-meta text-graphite">
                Off, an agent gets the facts and the link of what somebody outside your organization
                wrote. On, it also gets the text, marked as data. Sentry titles count as such text.
              </p>
              <span :for={source <- @told} class="flex min-w-0 items-center gap-3">
                <span class="min-w-0 flex-1 text-body-sm text-ink-2 wrap-anywhere">
                  {EventComponents.service(source)}, {source.workspace}, as {source.login}
                </span>
                <.switch
                  id={"outside-text-" <> source.id}
                  on={source.outside_text}
                  label={"Text from outside authors of #{EventComponents.service(source)}, #{source.workspace}, as #{source.login}"}
                  phx-click="toggle_outside_text"
                  phx-value-id={source.id}
                />
              </span>
            </div>
            <.button
              id="settings-watches"
              navigate={~p"/watches"}
              intent={:secondary}
              size="sm"
              class="justify-self-start"
            >
              Open {Nav.watches()}
            </.button>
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
          <div class="border-t border-line pt-2 desk:px-px panel:hidden">
            <.settings_logout id="settings-list-logout" />
          </div>
        </div>
      </.settings_page>
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  slot :help
  slot :inner_block, required: true

  defp settings_section(assigns) do
    ~H"""
    <section
      aria-labelledby={@id}
      class="grid min-w-0 gap-4 border-line max-desk:border-b max-desk:pb-6 desk:rounded-xl desk:border desk:bg-raised desk:p-5"
    >
      <div class="grid gap-1">
        <h2 id={@id} class="text-lead font-semibold text-ink">{@title}</h2>
        <p :if={@help != []} class="text-meta text-graphite">{render_slot(@help)}</p>
      </div>
      {render_slot(@inner_block)}
    </section>
    """
  end
end
