defmodule OnticWeb.ServicesLive do
  @moduledoc """
  /settings/services (ontic.web.shell.req.services_page): the logins of other services on this
  machine, each with a switch that lets Ontic read it (`Ontic.Events`), what of it may reach an
  agent, and the linked machines, whose logins are turned on there.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents,
    only: [lamp: 1, page_head: 1, settings_page: 1, settings_section: 1]

  alias Ontic.Events
  alias OnticWeb.Components.EventComponents
  alias OnticWeb.Nav
  alias Phoenix.LiveView.AsyncResult

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    socket = assign(socket, services: AsyncResult.loading(), told: [], machines: [])
    if connected?(socket), do: {:ok, read(socket)}, else: {:ok, socket}
  end

  # An adapter may ask another program for its logins, so the page does not wait for them.
  defp read(socket) do
    socket
    |> assign(told: Events.told_here(), machines: Events.Linked.machines())
    |> assign_async(:services, fn -> {:ok, %{services: Events.services()}} end, reset: true)
  end

  @impl Phoenix.LiveView
  def handle_event("ask_again", _params, socket), do: {:noreply, read(socket)}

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

  defp toggle(provider, %{source_id: nil} = login) do
    {:ok, source} = Events.connect(provider, login, login.domain)
    %{login | source_id: source.id}
  end

  defp toggle(_provider, login) do
    :ok = Events.disconnect(login.source_id)
    %{login | source_id: nil}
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
      <.settings_page id="services-page" active={@nav_active} tab="services">
        <.page_head crumbs={@crumbs} show_current_crumb={false} />
        <div class="grid max-w-(--o-layout-object) gap-5">
          <.settings_section id="services-h" title="On this machine">
            <:help>
              What happens in a connected service can wake an agent, such as a new issue. Off, Ontic
              reads nothing there and its subscriptions wait.
            </:help>
            <.async_result :let={services} assign={@services}>
              <:loading>
                <p class="flex items-center gap-2 text-body-sm text-graphite">
                  <.spinner /> Asking for the logins of this machine
                </p>
              </:loading>
              <:failed>
                <p id="services-failed" class="text-body-sm text-graphite">
                  Could not read the logins on this machine. Open this page again to retry.
                </p>
              </:failed>
              <p :if={services == []} class="text-body-sm text-graphite">
                This Ontic knows no other service yet.
              </p>
              <ul :if={services != []} id="services" class="grid gap-3">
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
                      <span :if={login.note} class="basis-full text-meta text-graphite">
                        {login.note}
                      </span>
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
                  <.nothing :if={service.logins == []} missing={service.missing} />
                </li>
              </ul>
              <.button
                :if={
                  Enum.any?(services, &(&1.logins == [] or Enum.any?(&1.logins, fn l -> l.error end)))
                }
                id="services-ask-again"
                intent={:secondary}
                size="sm"
                class="mt-3 justify-self-start"
                phx-click="ask_again"
              >
                Ask again
              </.button>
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
                wrote. On, it also gets the text, marked as data. Sentry titles count as such text, and
                in Jira what customers and apps wrote.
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
              :if={@services.ok? and @services.result != []}
              id="settings-watches"
              navigate={~p"/watches"}
              intent={:secondary}
              size="sm"
              class="justify-self-start"
            >
              Open {Nav.watches()}
            </.button>
          </.settings_section>
          <.settings_section :if={@machines != []} id="services-linked-h" title="On linked machines">
            <:help>
              A login is turned on in the Ontic of the machine that has it. Open Settings, Services
              there. Once it is on, agents here can listen to it too, as far as the link allows.
            </:help>
            <ul id="services-linked" class="grid gap-1">
              <li :for={name <- @machines}>
                <.link
                  navigate={"/instances#peer-instance-" <> name}
                  class="inline-flex min-h-(--o-hit) items-center gap-2 text-body-sm font-semibold text-ink hover:underline"
                >
                  <.icon name="hero-computer-desktop-mini" class="size-4 shrink-0 text-icon" />
                  {name}
                </.link>
              </li>
            </ul>
          </.settings_section>
        </div>
      </.settings_page>
    </Layouts.app>
    """
  end

  attr :missing, :any, required: true

  # Red is for what was there and does not work.
  defp nothing(%{missing: {:failing, words}} = assigns) do
    assigns = assign(assigns, words: words)

    ~H"""
    <.lamp kind="stuck" variant={:text} class="min-w-0 shrink! whitespace-normal!">
      {@words}
    </.lamp>
    """
  end

  defp nothing(assigns) do
    assigns =
      assign(assigns,
        words:
          case assigns.missing do
            {:absent, words} -> words
            nil -> "No login on this machine yet."
          end
      )

    ~H"""
    <span class="text-body-sm text-graphite">{@words}</span>
    """
  end
end
