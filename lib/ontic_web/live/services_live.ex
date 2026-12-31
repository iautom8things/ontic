defmodule OnticWeb.ServicesLive do
  @moduledoc """
  /settings/services (ontic.web.shell.req.services_page): the logins of other services on this
  machine, each with a switch that lets Ontic read it (`Ontic.Events`), what of it may reach an
  agent, and the logins of linked machines with their switches (`OnticWeb.LinkedLogins`). Another
  machine can keep a login, so that a second one with the same login reads while this one sleeps
  (`Ontic.Events.Home`). That one lists what it keeps.
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents,
    only: [lamp: 1, page_head: 1, settings_page: 1, settings_section: 1]

  alias Ontic.{Events, Instances}
  alias Ontic.Events.{Home, Lead}
  alias OnticWeb.Components.EventComponents
  alias OnticWeb.{LinkedLogins, Nav}
  alias Phoenix.LiveView.AsyncResult

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    socket =
      assign(socket,
        services: AsyncResult.loading(),
        told: [],
        there: %{},
        machines: [],
        refused: %{},
        kept: [],
        keeping: nil,
        # The logins another machine is asked about now, each with {what, machine}: one of this
        # machine by its source, one there by its `key/3`.
        taps: %{}
      )

    if connected?(socket), do: {:ok, read(socket)}, else: {:ok, socket}
  end

  # An adapter may ask another program for its logins, so the page does not wait for them.
  defp read(socket) do
    socket
    |> told()
    |> assign(machines: Events.Linked.machines(), refused: %{})
    |> assign_async(:services, fn -> {:ok, %{services: Events.services()}} end, reset: true)
    |> ask_there()
  end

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
     |> update(:taps, &Map.delete(&1, key))
     |> update(:refused, &(&1 |> Map.delete(key) |> Map.merge(refused)))
     |> ask_there(name)}
  end

  def handle_async({:asked, id, what, machine}, answer, socket) do
    answer =
      with {:exit, _why} <- answer,
           do: {:ok, {:error, "Ontic could not ask #{machine}. Try again."}}

    socket = socket |> update(:taps, &Map.delete(&1, id)) |> read()
    {:noreply, say(what, elem(answer, 1), id, machine, socket)}
  end

  # A login there, as a tap names it.
  defp key(machine, provider, login),
    do: {machine, provider, login.workspace, login.login, to_string(login.domain)}

  defp dom_id(machine, provider, login) do
    hash = :erlang.phash2(key(machine, provider, login))
    "service-there-#{machine}-#{provider}-#{hash}"
  end

  # What this machine reads now, and what it keeps for others.
  defp told(socket) do
    here = Events.here()
    readers = Lead.readers_of(Enum.map(here, & &1.id))
    kept = for source <- here, reading = readers[source.id], do: {source, reading}
    assign(socket, told: Events.told_here(), kept: kept)
  end

  @impl Phoenix.LiveView
  def handle_event("ask_again", _params, socket), do: {:noreply, read(socket)}

  # The logins stand as they were read, so one tap asks no service again.
  def handle_event("toggle_service", %{"provider" => provider, "at" => at}, socket) do
    with %{ok?: true, result: services} <- socket.assigns.services,
         %{logins: logins} <- Enum.find(services, &(&1.provider == provider)),
         {at, ""} <- Integer.parse(at),
         %{workspace: "" <> _, home: ""} = login <- Enum.at(logins, at) do
      login = toggle(provider, login)

      services =
        for service <- services do
          if service.provider == provider,
            do: %{service | logins: List.replace_at(logins, at, login)},
            else: service
        end

      {:noreply, socket |> assign(services: AsyncResult.ok(services)) |> told()}
    else
      # The machine that keeps it hears of it.
      %{source_id: id, home: home} -> {:noreply, ask(socket, id, :off, home)}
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

    if source && not is_map_key(socket.assigns.taps, key) do
      {:noreply,
       socket
       |> update(:taps, &Map.put(&1, key, {:turn, name}))
       |> start_async({:turned, name, key}, fn ->
         LinkedLogins.tell_outside_text(name, id, not source.on)
       end)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("keep", %{"id" => id}, socket) do
    case login(socket, id) do
      nil -> {:noreply, socket}
      login -> {:noreply, assign(socket, keeping: %{login: login, error: nil})}
    end
  end

  def handle_event("close_keep", _params, socket), do: {:noreply, assign(socket, keeping: nil)}

  def handle_event(
        "keep_at",
        %{"machine" => machine},
        %{assigns: %{keeping: %{login: l}}} = socket
      ) do
    if machine in keepers(socket.assigns.machines, l.domain),
      do:
        {:noreply,
         socket |> assign(keeping: %{login: l, error: nil}) |> ask(l.source_id, :keep, machine)},
      else: {:noreply, socket}
  end

  def handle_event("take_back", %{"id" => id}, socket) do
    case login(socket, id) do
      %{home: "" <> _ = home} when home != "" -> {:noreply, ask(socket, id, :back, home)}
      _none -> {:noreply, socket}
    end
  end

  # A login without direct messages has nothing to turn there.
  defp turn_there(socket, %{"machine" => name, "provider" => provider} = tapped, what) do
    key = {name, provider, tapped["workspace"], tapped["login"], tapped["domain"]}

    login =
      for %{provider: ^provider, logins: logins} <- socket.assigns.there[name][:services] || [],
          login <- logins,
          key(name, provider, login) == key and not is_map_key(socket.assigns.taps, key),
          is_boolean(login[what]),
          do: login

    case login do
      [login] ->
        socket
        |> update(:taps, &Map.put(&1, key, {:turn, name}))
        |> start_async({:turned, name, key}, fn ->
          LinkedLogins.turn(name, provider, login, what, not login[what])
        end)

      _gone_or_tapped ->
        socket
    end
  end

  # Another machine can take its time to answer, above all one that sleeps. The page goes on
  # meanwhile, and a second tap on the same login does nothing.
  defp ask(%{assigns: %{taps: taps}} = socket, id, _what, _machine) when is_map_key(taps, id),
    do: socket

  defp ask(socket, id, what, machine) do
    socket
    |> update(:taps, &Map.put(&1, id, {what, machine}))
    |> start_async({:asked, id, what, machine}, fn ->
      Events.finish(fn -> tapped(what, id, machine) end)
    end)
  end

  defp tapped(:keep, id, machine), do: Home.give(id, machine)
  defp tapped(:back, id, _home), do: Home.take_back(id)
  defp tapped(:off, id, _home), do: Events.disconnect(id)

  # The sheet of this login says why not while it is open.
  defp say(:keep, {:error, why}, id, _machine, %{assigns: %{keeping: %{login: l}}} = socket)
       when l.source_id == id,
       do: assign(socket, keeping: %{login: l, error: why})

  defp say(:keep, answer, id, machine, socket) do
    socket =
      if match?(%{login: %{source_id: ^id}}, socket.assigns.keeping),
        do: assign(socket, keeping: nil),
        else: socket

    case answer do
      :ok -> put_flash(socket, :info, "#{machine} keeps this login now.")
      {:waiting, why} -> put_flash(socket, :info, why)
      {:error, why} -> put_flash(socket, :error, why)
    end
  end

  defp say(:back, answer, _id, home, socket) do
    {kind, words} =
      case answer do
        :ok ->
          {:info, "#{Instances.name()} reads this login by itself again."}

        :stays ->
          {:info, "Taken back. Another machine reads on for #{home}."}

        :returns ->
          {:info, "#{home} gives it back, which takes a moment."}

        {:error, why} ->
          {:error, why <> " To take it back without that machine, turn the login off and on."}
      end

    put_flash(socket, kind, words)
  end

  defp say(:off, {:error, why}, _id, _home, socket), do: put_flash(socket, :error, why)
  defp say(:off, _done, _id, _home, socket), do: socket

  defp login(%{assigns: %{services: %{ok?: true, result: services}}}, id) do
    Enum.find_value(services, fn service ->
      login = Enum.find(service.logins, &(&1.source_id == id))
      login && Map.put(login, :provider, service.provider)
    end)
  end

  defp login(_not_read, _id), do: nil

  # The linked machines that may know of this domain.
  defp keepers(machines, domain),
    do: Enum.filter(machines, &match?({:ok, _peer}, Events.Linked.peer(&1, domain)))

  defp toggle(provider, %{source_id: nil} = login) do
    {:ok, source} = Events.connect(provider, login, login.domain)
    %{login | source_id: source.id, home: source.home, given: source.given}
  end

  defp toggle(_provider, login) do
    :ok = Events.disconnect(login.source_id)
    %{login | source_id: nil, home: "", given: false}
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
                  <div :for={{login, i} <- Enum.with_index(service.logins)} class="grid min-w-0 gap-1">
                    <span class="flex min-w-0 items-center gap-3">
                      <.login login={login} />
                      <span
                        :if={match?({:off, _home}, @taps[login.source_id])}
                        id={"service-asking-" <> login.source_id}
                        role="status"
                        class="text-meta text-graphite"
                      >
                        Asking {login.home}
                      </span>
                      <.switch
                        :if={login.workspace}
                        id={"service-switch-#{service.provider}-#{i}"}
                        on={login.source_id != nil}
                        disabled={is_map_key(@taps, login.source_id)}
                        label={"Connect #{EventComponents.service(service)}, #{login.workspace}"}
                        phx-click="toggle_service"
                        phx-value-provider={service.provider}
                        phx-value-at={i}
                      />
                    </span>
                    <.keeper login={login} machines={@machines} tap={@taps[login.source_id]} />
                  </div>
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
          <.settings_section
            :if={Enum.any?(@kept, fn {s, _readers} -> s.reader != "" or s.home == "" end)}
            id="services-kept-h"
            title="Kept for other machines"
          >
            <:help>
              This machine keeps what was read and asks one of the others for each read. When that
              one sleeps, the next one goes on.
            </:help>
            <ul id="services-kept" class="grid gap-3">
              <li
                :for={{source, readers} <- @kept}
                id={"service-kept-" <> source.id}
                class="flex min-w-0 items-center gap-3"
              >
                <span class="grid min-w-0 flex-1 gap-0.5">
                  <span class="min-w-0 text-body-sm font-semibold text-ink wrap-anywhere">
                    {EventComponents.service(source)}, {source.workspace}
                  </span>
                  <span class="min-w-0 text-meta text-ink-2 wrap-anywhere">
                    {EventComponents.who_reads(source, readers)}
                  </span>
                </span>
                <.button
                  navigate={~p"/watches?#{%{source: source.id}}"}
                  intent={:secondary}
                  size="sm"
                  aria-label={"Show who reads #{EventComponents.service(source)}, #{source.workspace}"}
                >
                  Show
                </.button>
              </li>
            </ul>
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
      <.keep_sheet
        :if={@keeping}
        keeping={@keeping}
        machines={@machines}
        tap={@taps[@keeping.login.source_id]}
      />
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
    <div :for={service <- @at.services || []} class="grid min-w-0 gap-1">
      <span class="text-body-sm font-semibold text-ink">{EventComponents.service(service)}</span>
      <div
        :for={login <- service.logins}
        id={dom_id(@name, service.provider, login)}
        class="grid min-w-0"
      >
        <span class="flex min-w-0 items-center gap-3">
          <.login login={login} />
          <.switch
            :if={login.workspace}
            id={dom_id(@name, service.provider, login) <> "-switch"}
            on={login.on}
            disabled={is_map_key(@taps, key(@name, service.provider, login))}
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
          :if={login.direct != nil and LinkedLogins.turns_direct?(@name)}
          class="flex min-w-0 items-center gap-3"
        >
          <span class="min-w-0 flex-1 text-meta text-graphite">
            <span class="font-semibold text-ink-2">Include DMs.</span>
            On, a watch that you make may follow all direct and group messages of this login, also for
            an agent on a linked machine. Off, nothing new is read and what waits is dropped.
          </span>
          <.switch
            id={dom_id(@name, service.provider, login) <> "-direct"}
            on={login.direct}
            disabled={is_map_key(@taps, key(@name, service.provider, login))}
            label={"Include DMs of #{EventComponents.service(service)}, #{login.workspace}, as #{login.login}, on #{@name}"}
            phx-click="toggle_direct_there"
            phx-value-machine={@name}
            phx-value-provider={service.provider}
            phx-value-workspace={login.workspace}
            phx-value-login={login.login}
            phx-value-domain={login.domain}
          />
        </span>
        <span
          :if={login.direct != nil and not LinkedLogins.turns_direct?(@name)}
          class="text-meta text-graphite"
        >
          Include DMs is {if login.direct, do: "on", else: "off"}. {@name} runs an older Ontic, so its
          own Settings have the switch.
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
          <.switch
            id={"outside-text-#{@name}-#{source.id}"}
            on={source.on}
            disabled={is_map_key(@taps, {@name, source.id})}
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

  attr :login, :map, required: true
  attr :machines, :list, required: true
  attr :tap, :any, required: true, doc: "{what, machine} while that machine is asked"

  # Another machine can keep a login that is on, and then says so here.
  defp keeper(%{login: %{source_id: nil}} = assigns), do: ~H""

  defp keeper(%{login: %{home: ""}} = assigns) do
    ~H"""
    <.button
      :if={keepers(@machines, @login.domain) != []}
      id={"service-keep-" <> @login.source_id}
      intent={:tertiary}
      size="sm"
      class="-ml-3 justify-self-start"
      phx-click="keep"
      phx-value-id={@login.source_id}
      aria-haspopup="dialog"
      disabled={@tap != nil}
    >
      {asking(@tap, :keep) || "Keep reading while #{Instances.name()} sleeps"}
    </.button>
    """
  end

  defp keeper(assigns) do
    ~H"""
    <div
      id={"service-home-" <> @login.source_id}
      class="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-1 text-meta text-ink-2"
    >
      <span class="min-w-0 flex-1 basis-56 wrap-anywhere">
        {if @login.given,
          do: "#{@login.home} keeps it and asks this machine for each read",
          else: "Waits for #{@login.home}. Until then this machine reads on"}
      </span>
      <.button
        id={"service-take-back-" <> @login.source_id}
        intent={:tertiary}
        size="sm"
        phx-click="take_back"
        phx-value-id={@login.source_id}
        disabled={@tap != nil}
      >
        {asking(@tap, :back) || "Take it back"}
      </.button>
    </div>
    """
  end

  # What the button that was tapped says until the answer is here.
  defp asking({what, machine}, what), do: "Asking #{machine}"
  defp asking(_other, _what), do: nil

  attr :keeping, :map, required: true
  attr :machines, :list, required: true
  attr :tap, :any, required: true

  defp keep_sheet(assigns) do
    ~H"""
    <.sheet
      id="keep-sheet"
      close="close_keep"
      desk={:dialog}
      role="dialog"
      aria-labelledby="keep-title"
    >
      <div class="grid gap-4">
        <header class="flex items-start gap-3">
          <h2 id="keep-title" class="min-w-0 flex-1 text-body font-semibold text-ink wrap-anywhere">
            Keep reading while {Instances.name()} sleeps
          </h2>
          <.icon_button
            id="keep-close"
            icon="hero-x-mark"
            label="Close"
            phx-click="close_keep"
            class="-my-2 -mr-2"
          />
        </header>
        <p class="text-body-sm text-ink-2 wrap-anywhere">
          Pick a machine that is always on. It keeps what was read from {EventComponents.service(
            @keeping.login
          )}, {@keeping.login.workspace}, and asks {Instances.name()} for each read.
        </p>
        <p class="text-body-sm text-ink-2">
          A second machine with the same login can then read while this one sleeps. Turn the login
          on there too, and pick the same machine.
        </p>
        <p :if={@keeping.error} id="keep-error" class="text-meta text-stuck-ink wrap-anywhere">
          {@keeping.error}
        </p>
        <ul id="keep-machines" class="grid gap-2">
          <li :for={machine <- keepers(@machines, @keeping.login.domain)}>
            <.button
              id={"keep-at-" <> machine}
              intent={:secondary}
              class="w-full"
              phx-click="keep_at"
              phx-value-machine={machine}
              disabled={@tap != nil}
            >
              {if @tap == {:keep, machine}, do: "Asking #{machine}", else: machine}
            </.button>
          </li>
        </ul>
      </div>
    </.sheet>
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
