defmodule OnticWeb.ServicesLive do
  @moduledoc """
  /settings/services (ontic.web.shell.req.services_page): the logins of other services on this
  machine, each with a switch that lets Ontic read it (`Ontic.Events`), what of it may reach an
  agent, and the logins of linked machines with their switches (`OnticWeb.LinkedLogins`).
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents,
    only: [lamp: 1, page_head: 1, settings_page: 1, settings_section: 1]

  alias Ontic.{Events, Instances}
  alias OnticWeb.Components.EventComponents
  alias OnticWeb.{LinkedLogins, Nav, Paths}
  alias Phoenix.LiveView.AsyncResult

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    socket =
      assign(socket,
        asked: params["service"],
        services: AsyncResult.loading(),
        told: [],
        there: %{},
        taps: MapSet.new(),
        refused: %{},
        framed?: Paths.framed?()
      )

    if connected?(socket), do: {:ok, read(socket)}, else: {:ok, socket}
  end

  # An adapter may ask another program for its logins, so the page does not wait for them.
  defp read(socket) do
    socket
    |> assign(told: Events.told_here(), refused: %{})
    |> assign_async(:services, fn -> {:ok, %{services: Events.services()}} end, reset: true)
    |> ask_there()
  end

  # A frame shows no third machine.
  defp ask_there(%{assigns: %{framed?: true}} = socket), do: socket

  # What each linked machine has, by name: its `services` and `told`, or in `note` why there are none.
  defp ask_there(socket) do
    there =
      Map.new(LinkedLogins.machines(), fn {name, silent} ->
        {name, %{services: nil, told: nil, note: silent}}
      end)

    for {name, %{note: nil}} <- there, reduce: assign(socket, there: there) do
      socket -> ask_there(socket, name)
    end
  end

  defp ask_there(socket, name),
    do: start_async(socket, {:there, name}, fn -> LinkedLogins.read(name) end)

  @impl Phoenix.LiveView
  def handle_async({:there, name}, answer, socket) do
    now =
      case answer do
        {:ok, {:ok, found}} -> Map.put(found, :note, nil)
        # What it showed before stays, with the reason why it is not new.
        {:ok, {:error, why}} -> %{note: why}
        {:exit, _why} -> %{note: "Ontic could not read the logins of #{name}."}
      end

    # It can be gone from the list since.
    {:noreply,
     update(socket, :there, fn
       %{^name => was} = there -> %{there | name => Map.merge(was, now)}
       there -> there
     end)}
  end

  def handle_async({:turned, name, key}, answer, socket) do
    refused =
      case answer do
        {:ok, :ok} -> %{}
        {:ok, {:error, why}} -> %{key => why}
        {:exit, _why} -> %{key => "That did not reach #{name}."}
      end

    {:noreply,
     socket
     |> update(:taps, &MapSet.delete(&1, key))
     |> update(:refused, &(&1 |> Map.delete(key) |> Map.merge(refused)))
     |> ask_there(name)}
  end

  # A login there, as a tap names it.
  defp key(machine, provider, login),
    do: {machine, provider, login.workspace, login.login, to_string(login.domain)}

  defp dom_id(machine, provider, login) do
    hash = :erlang.phash2(key(machine, provider, login))
    "service-there-#{machine}-#{provider}-#{hash}"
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

  # That machine does it, once until it answers, and is asked again for what holds then.
  def handle_event("toggle_there", tapped, socket),
    do: {:noreply, turn_there(socket, tapped, :on)}

  def handle_event("toggle_direct_there", tapped, socket),
    do: {:noreply, turn_there(socket, tapped, :direct)}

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

  def handle_event("toggle_outside_text_there", %{"machine" => name, "id" => id}, socket) do
    key = {name, id}
    source = Enum.find(socket.assigns.there[name][:told] || [], &(&1.id == id))

    if source && key not in socket.assigns.taps do
      {:noreply,
       socket
       |> update(:taps, &MapSet.put(&1, key))
       |> start_async({:turned, name, key}, fn ->
         LinkedLogins.tell_outside_text(name, id, not source.on)
       end)}
    else
      {:noreply, socket}
    end
  end

  # A login without direct messages has nothing to turn there.
  defp turn_there(socket, %{"machine" => name, "provider" => provider} = tapped, what) do
    key = {name, provider, tapped["workspace"], tapped["login"], tapped["domain"]}

    login =
      for %{provider: ^provider, logins: logins} <- socket.assigns.there[name][:services] || [],
          login <- logins,
          key(name, provider, login) == key and key not in socket.assigns.taps,
          is_boolean(login[what]),
          do: login

    case login do
      [login] ->
        socket
        |> update(:taps, &MapSet.put(&1, key))
        |> start_async({:turned, name, key}, fn ->
          LinkedLogins.turn(name, provider, login, what, not login[what])
        end)

      _gone_or_tapped ->
        socket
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
          <.settings_section
            id="services-h"
            title={if @framed?, do: "On #{Instances.name()}", else: "On this machine"}
          >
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
                  <%!-- A failing login on Home links to its service. --%>
                  <.reveal
                    :if={@asked == service.provider}
                    id="services-reveal"
                    target={"service-" <> service.provider}
                  />
                  <span class="font-semibold text-ink">{EventComponents.service(service)}</span>
                  <span
                    :for={{login, i} <- Enum.with_index(service.logins)}
                    class="flex min-w-0 items-center gap-3"
                  >
                    <.login login={login} />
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
              :if={@services.ok? and @services.result != [] and !@framed?}
              id="settings-watches"
              navigate={~p"/watches"}
              intent={:secondary}
              size="sm"
              class="justify-self-start"
            >
              Open {Nav.watches()}
            </.button>
          </.settings_section>
          <.settings_section :if={@there != %{}} id="services-linked-h" title="On linked machines">
            <:help>
              On, that machine reads the login, and it can wake agents there and here, as far as the
              link allows. Off, that machine reads nothing there and its subscriptions wait.
            </:help>
            <ul id="services-linked" class="grid gap-5">
              <li :for={{name, at} <- @there} id={"services-on-" <> name} class="grid min-w-0 gap-2">
                <.link
                  navigate={"/instances#peer-instance-" <> name}
                  class="inline-flex min-h-(--o-hit) items-center gap-2 text-body-sm font-semibold text-ink hover:underline"
                >
                  <.icon name="hero-computer-desktop-mini" class="size-4 shrink-0 text-icon" />
                  {name}
                </.link>
                <.machine name={name} at={at} taps={@taps} refused={@refused} />
              </li>
            </ul>
          </.settings_section>
        </div>
      </.settings_page>
    </Layouts.app>
    """
  end

  attr :login, :map, required: true

  defp login(assigns) do
    ~H"""
    <span class="flex min-w-0 flex-1 flex-wrap items-center gap-x-2 gap-y-1 text-body-sm text-ink-2">
      <span :if={@login.workspace} class="min-w-0 wrap-anywhere">
        {@login.workspace}, as {@login.login}
      </span>
      <.domain_tag domain={@login.domain} />
      <.lamp
        :if={@login.error}
        kind="stuck"
        variant={:text}
        class="min-w-0 shrink! whitespace-normal!"
      >
        {@login.error}
      </.lamp>
      <span :if={@login.note} class="basis-full text-meta text-graphite">
        {@login.note}
      </span>
    </span>
    """
  end

  attr :name, :string, required: true

  attr :at, :map,
    required: true,
    doc: "its `services` and `told`, nil until it answered, and why not in `note`"

  attr :taps, :any, required: true
  attr :refused, :map, required: true

  defp machine(assigns) do
    assigns = assign(assigns, :reads_only?, Ontic.Fleet.Store.reads_only?(assigns.name))

    ~H"""
    <p
      :if={@at.note}
      id={"services-note-" <> @name}
      role="status"
      class="text-body-sm text-graphite wrap-anywhere"
    >
      {@at.note}
    </p>
    <p
      :if={@at.note == nil and @at.services == nil}
      class="flex items-center gap-2 text-body-sm text-graphite"
    >
      <.spinner /> Asking {@name}
    </p>
    <p :if={@at.services == []} class="text-body-sm text-graphite">No login to show.</p>
    <p
      :if={@reads_only? and @at.services not in [nil, []]}
      id={"services-reads-only-" <> @name}
      class="text-meta text-graphite wrap-anywhere"
    >
      {@name} only connects to this machine. Turn its logins on and off there.
    </p>
    <div :for={service <- @at.services || []} class="grid min-w-0 gap-1">
      <span class="text-body-sm font-semibold text-ink">{EventComponents.service(service)}</span>
      <div
        :for={login <- service.logins}
        id={dom_id(@name, service.provider, login)}
        class="grid min-w-0"
      >
        <span class="flex min-w-0 items-center gap-3">
          <.login login={login} />
          <.state :if={login.workspace && @reads_only?} on={login.on} />
          <.switch
            :if={login.workspace && !@reads_only?}
            id={dom_id(@name, service.provider, login) <> "-switch"}
            on={login.on}
            disabled={key(@name, service.provider, login) in @taps}
            label={"Connect #{EventComponents.service(service)}, #{login.workspace}, on #{@name}"}
            phx-click="toggle_there"
            phx-value-machine={@name}
            phx-value-provider={service.provider}
            phx-value-workspace={login.workspace}
            phx-value-login={login.login}
            phx-value-domain={login.domain}
          />
        </span>
        <span
          :if={login.direct != nil}
          class="flex min-w-0 items-center gap-3"
        >
          <span class="min-w-0 flex-1 text-meta text-graphite">
            <span class="font-semibold text-ink-2">Include DMs.</span>
            On, a watch that you make may follow all direct and group messages of this login, also for
            an agent on a linked machine. Off, nothing new is read and what waits is dropped.
          </span>
          <.state :if={@reads_only?} on={login.direct} />
          <.switch
            :if={!@reads_only?}
            id={dom_id(@name, service.provider, login) <> "-direct"}
            on={login.direct}
            disabled={key(@name, service.provider, login) in @taps}
            label={"Include DMs of #{EventComponents.service(service)}, #{login.workspace}, as #{login.login}, on #{@name}"}
            phx-click="toggle_direct_there"
            phx-value-machine={@name}
            phx-value-provider={service.provider}
            phx-value-workspace={login.workspace}
            phx-value-login={login.login}
            phx-value-domain={login.domain}
          />
        </span>
        <.refusal
          :if={why = @refused[key(@name, service.provider, login)]}
          id={dom_id(@name, service.provider, login) <> "-refusal"}
        >
          {why}
        </.refusal>
      </div>
      <.nothing :if={service.logins == []} missing={service.missing} />
    </div>
    <div :if={@at.told not in [nil, []]} id={"outside-text-on-" <> @name} class="grid min-w-0 gap-1">
      <span class="text-body-sm font-semibold text-ink">Text from outside authors</span>
      <p class="text-meta text-graphite">
        Off, an agent on {@name} gets the facts and the link of what somebody outside your organization
        wrote. On, it also gets the text, marked as data.
      </p>
      <div :for={source <- @at.told} class="grid min-w-0">
        <span class="flex min-w-0 items-center gap-3">
          <span class="min-w-0 flex-1 text-body-sm text-ink-2 wrap-anywhere">
            {EventComponents.service(source)}, {source.workspace}, as {source.login}
          </span>
          <.state :if={@reads_only?} on={source.on} />
          <.switch
            :if={!@reads_only?}
            id={"outside-text-#{@name}-#{source.id}"}
            on={source.on}
            disabled={{@name, source.id} in @taps}
            label={"Text from outside authors of #{EventComponents.service(source)}, #{source.workspace}, as #{source.login}, on #{@name}"}
            phx-click="toggle_outside_text_there"
            phx-value-machine={@name}
            phx-value-id={source.id}
          />
        </span>
        <.refusal
          :if={why = @refused[{@name, source.id}]}
          id={"outside-text-#{@name}-#{source.id}-refusal"}
        >
          {why}
        </.refusal>
      </div>
    </div>
    <p
      :if={@at.told == nil and Enum.any?(@at.services || [], &Enum.any?(&1.logins, fn l -> l.on end))}
      class="text-meta text-graphite"
    >
      {@name} runs an older Ontic, so its own Settings have the switch for text from outside authors.
    </p>
    """
  end

  attr :on, :boolean, required: true

  # What a switch would show, where nothing can be turned from here.
  defp state(assigns) do
    ~H"""
    <span class="flex min-h-(--o-hit) shrink-0 items-center text-body-sm font-semibold text-ink-2">
      {if @on, do: "On", else: "Off"}
    </span>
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
