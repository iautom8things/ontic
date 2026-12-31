defmodule OnticWeb.LinkedSettingsLive do
  @moduledoc """
  /instances/:instance/settings: the settings of a linked machine
  (ontic.web.shell.req.linked_settings). It shows what `OnticWeb.LinkedSettings.read/1` answers and
  sends each change there, once. What belongs to this browser has its place on that machine.
  """
  use OnticWeb, :live_view

  import OnticWeb.LimitComponents, only: [limit_fields: 1]
  import OnticWeb.ShellComponents, only: [page_head: 1, settings_page: 1, settings_section: 1]
  import OnticWeb.ThreadComponents, only: [pair: 1]

  alias Ontic.Instances
  alias Ontic.Ops.Capacity.Weight
  alias OnticWeb.{InstancesComponents, LimitComponents, LinkedServers, LinkedSettings}
  alias OnticWeb.InstancesLive.{GithubSheet, SignInSheet}
  alias OnticWeb.LinkedSettingsLive.ServerSheet

  @doc "The settings page of the linked machine `name`, or of this one for an empty name."
  @spec path(String.t()) :: String.t()
  def path(""), do: ~p"/settings"
  def path(name), do: ~p"/instances/#{name}/settings"

  @impl Phoenix.LiveView
  def mount(_params, _session, socket),
    do:
      {:ok,
       assign(socket,
         settings: nil,
         why: nil,
         busy?: false,
         note: nil,
         mark: nil,
         unlink: nil,
         server: nil,
         github_open?: false,
         signing: nil,
         model: nil,
         images: nil,
         typed: %{},
         limit_error: nil
       )}

  @impl Phoenix.LiveView
  def handle_params(%{"instance" => name}, _uri, socket) do
    socket = assign(socket, machine: name, machines: LinkedSettings.machines())
    {:noreply, if(connected?(socket), do: read(socket), else: socket)}
  end

  defp read(%{assigns: %{machine: name}} = socket) do
    socket
    |> assign(why: nil, busy?: true)
    |> start_async(:read, fn -> LinkedSettings.read(name) end)
  end

  # One change goes out at a time, and none twice.
  defp change(%{assigns: %{busy?: true}} = socket, _part, _params), do: socket
  defp change(%{assigns: %{settings: nil}} = socket, _part, _params), do: socket
  defp change(socket, nil, _params), do: socket

  defp change(%{assigns: %{machine: name}} = socket, %{seen: seen}, params) do
    socket
    |> assign(busy?: true)
    |> start_async({:change, params.set}, fn ->
      LinkedSettings.change(name, Map.put(params, :seen, seen))
    end)
  end

  # What they typed or picked stays, also when the settings come anew. Only the part that was
  # saved starts again.
  defp show(socket, settings), do: assign(socket, settings: settings, busy?: false)

  defp saved(socket, "limits"), do: assign(socket, typed: %{}, limit_error: nil)
  defp saved(socket, "note"), do: assign(socket, note: nil)
  defp saved(socket, "model"), do: assign(socket, model: nil)
  defp saved(socket, "images"), do: assign(socket, images: nil)
  defp saved(socket, _switch), do: socket

  # Each limit they typed over, with what it was when they did.
  defp typed(socket, inputs) do
    values = socket.assigns.settings.limits.values

    typed =
      for {key, was} <- values,
          text = inputs[key],
          is_binary(text) and text != to_string(was),
          into: %{},
          do: {key, {text, was}}

    assign(socket, typed: typed, limit_error: nil)
  end

  defp limit_form(values, typed) do
    texts = Map.new(typed, fn {key, {text, _was}} -> {key, text} end)
    values |> Map.merge(texts) |> to_form(as: :limits)
  end

  defp moved(values, typed) do
    for {key, {_text, was}} <- typed, now = values[key], now != was, into: %{}, do: {key, now}
  end

  @impl Phoenix.LiveView
  def handle_async(:read, {:ok, {:ok, settings}}, socket), do: {:noreply, show(socket, settings)}

  def handle_async(:read, {:ok, {:error, why}}, socket),
    do: {:noreply, assign(socket, why: why, settings: nil, busy?: false)}

  def handle_async({:change, part}, {:ok, {:ok, settings}}, socket) do
    socket = socket |> show(settings) |> saved(part)
    {:noreply, socket |> put_flash(:info, said(part, socket.assigns)) |> assign(unlink: nil)}
  end

  # What it has now is read again, so the next tap names what stands there.
  def handle_async({:change, "limits"}, {:ok, {:error, why}}, socket),
    do: {:noreply, socket |> assign(limit_error: why) |> read()}

  def handle_async({:change, _part}, {:ok, {:error, why}}, socket),
    do: {:noreply, socket |> assign(unlink: nil) |> put_flash(:error, why) |> read()}

  def handle_async(:restore_server, {:ok, :ok}, socket), do: {:noreply, read(socket)}

  def handle_async(:restore_server, {:ok, {:error, errors}}, socket) do
    why = errors[:base] || "#{socket.assigns.machine} could not do that. Try again."
    {:noreply, socket |> put_flash(:error, why) |> read()}
  end

  def handle_async(_name, {:exit, _reason}, socket) do
    why = "Asking #{socket.assigns.machine} went wrong. Try again."
    {:noreply, assign(socket, why: why, settings: nil, busy?: false)}
  end

  # The link that was cut may be the one this page asks over, and then nothing here takes it back.
  defp said("unlink", %{unlink: %{name: name, you?: you?}, machine: machine}) do
    if you?,
      do: "Unlinked #{name} on #{machine}. Link it again there.",
      else: %{
        text: "Unlinked #{name} on #{machine}.",
        undo: "undo-unlink",
        undo_value: %{name: name}
      }
  end

  defp said("retry", %{machine: machine}), do: "Trying again on #{machine}."
  defp said("cancel", %{machine: machine}), do: "Cancelled on #{machine}."
  defp said("unwatch", %{machine: machine}), do: "Stopped watching on #{machine}."
  defp said(_part, %{machine: machine}), do: "Saved on #{machine}."

  @impl Phoenix.LiveView
  def handle_event("pick-machine", %{"machine" => name}, socket),
    do: {:noreply, push_navigate(socket, to: path(name))}

  def handle_event("retry", _params, socket), do: {:noreply, read(socket)}

  # A tap that comes before the settings do has nothing to change.
  def handle_event(_event, _params, %{assigns: %{settings: nil}} = socket), do: {:noreply, socket}

  def handle_event("type_limits", %{"limits" => %{} = inputs}, socket),
    do: {:noreply, typed(socket, inputs)}

  def handle_event("set_limits", %{"limits" => %{} = inputs}, socket) do
    %{settings: %{limits: limits}} = socket.assigns
    socket = typed(socket, inputs)
    changes = LimitComponents.changes(inputs, limits.values)

    cond do
      changes == %{} ->
        {:noreply, socket}

      Enum.any?(changes, fn {key, value} -> not Ontic.Settings.Schema.limit?(key, value) end) ->
        {:noreply, assign(socket, limit_error: "Enter whole numbers within the limits shown.")}

      true ->
        {:noreply, change(socket, limits, %{set: "limits", values: changes})}
    end
  end

  def handle_event("switch-program", %{"harness" => name, "program" => word}, socket)
      when word in ["on", "off"] do
    program = Enum.find(socket.assigns.settings.programs, &(to_string(&1.harness) == name))
    {:noreply, change(socket, program, %{set: "program", harness: name, on: word == "on"})}
  end

  def handle_event("switch-login", %{"login" => word} = params, socket)
      when word in ["on", "off"] do
    login = login(socket, params)
    {:noreply, change(socket, login, login && named(login, %{set: "login", on: word == "on"}))}
  end

  # It asks once, since it changes what the open sessions on the login may read.
  def handle_event("ask-mark", %{"domain" => domain} = params, socket)
      when domain in ["work", "personal"] do
    login = login(socket, params)
    domain = String.to_existing_atom(domain)

    {:noreply,
     assign(socket,
       mark:
         if(login && login.domain != domain,
           do: %{key: key(login), domain: domain, seen: login.seen, running: login.running}
         )
     )}
  end

  def handle_event("cancel-mark", _params, socket), do: {:noreply, assign(socket, mark: nil)}

  def handle_event("save-mark", _params, %{assigns: %{mark: %{} = mark}} = socket) do
    {harness, profile} = mark.key
    params = %{set: "mark", harness: harness, profile: profile, domain: mark.domain}
    {:noreply, socket |> change(mark, params) |> assign(mark: nil)}
  end

  # It asks once too: the other machine can no longer be reached from there.
  def handle_event("ask-unlink", %{"name" => name}, socket) do
    links = (socket.assigns.settings.reach || %{links: []}).links
    {:noreply, assign(socket, unlink: Enum.find(links, &(&1.name == name)))}
  end

  def handle_event("cancel-unlink", _params, socket), do: {:noreply, assign(socket, unlink: nil)}

  def handle_event("save-unlink", _params, %{assigns: %{unlink: %{name: name} = link}} = socket),
    do: {:noreply, change(socket, link, %{set: "unlink", name: name})}

  def handle_event("undo-unlink", %{"name" => name}, socket),
    do: {:noreply, socket |> clear_flash() |> change(%{seen: nil}, %{set: "relink", name: name})}

  def handle_event("retry-outbox", %{"id" => id}, socket),
    do: {:noreply, change(socket, %{seen: nil}, %{set: "retry", id: id})}

  def handle_event("cancel-outbox", %{"id" => id}, socket),
    do: {:noreply, change(socket, %{seen: nil}, %{set: "cancel", id: id})}

  def handle_event("cancel-remote-watch", %{"peer" => peer, "ref" => ref}, socket),
    do: {:noreply, change(socket, %{seen: nil}, %{set: "unwatch", peer: peer, ref: ref})}

  def handle_event("sign-in", params, %{assigns: %{settings: %{sign_ins: %{}}}} = socket) do
    case login(socket, params) do
      %{harness: harness, profile: profile, signed_in?: signed_in?} ->
        signing = %{program: harness, profile: profile, signed_in?: signed_in?}
        {:noreply, assign(socket, signing: signing)}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("add-login", _params, socket) do
    case socket.assigns.settings do
      %{sign_ins: %{makes: [first | _]}} -> {:noreply, assign(socket, signing: %{program: first})}
      _none -> {:noreply, socket}
    end
  end

  def handle_event("github-accounts", _params, %{assigns: %{settings: %{github: %{}}}} = socket),
    do: {:noreply, assign(socket, github_open?: true)}

  def handle_event("mcp-server", params, %{assigns: %{settings: %{servers: %{}}}} = socket) do
    server = Enum.find(servers(socket), &(&1.name == params["name"]))
    {:noreply, assign(socket, server: %{server: server})}
  end

  def handle_event("undo-mcp-server", %{"name" => name}, %{assigns: %{machine: machine}} = socket) do
    {:noreply,
     socket
     |> clear_flash()
     |> start_async(:restore_server, fn ->
       LinkedServers.change(machine, %{set: "restore", name: name})
     end)}
  end

  def handle_event("edit-note", params, socket) do
    login = login(socket, params)

    {:noreply,
     assign(socket, note: login && %{key: key(login), text: login.note, was: login.note})}
  end

  def handle_event("type-note", %{"note" => text}, %{assigns: %{note: %{} = note}} = socket)
      when is_binary(text),
      do: {:noreply, assign(socket, note: %{note | text: text})}

  def handle_event("cancel-note", _params, socket), do: {:noreply, assign(socket, note: nil)}

  def handle_event("save-note", %{"note" => note} = params, socket) when is_binary(note) do
    login = login(socket, params)
    {:noreply, change(socket, login, login && named(login, %{set: "note", note: note}))}
  end

  def handle_event("change-model", _params, socket) do
    part = socket.assigns.settings.model
    pick = part |> Map.take([:harness, :profile, :model]) |> Map.put(:was, part.seen)
    {:noreply, assign(socket, model: pick)}
  end

  def handle_event("pick-login", params, %{assigns: %{model: %{} = pick}} = socket) do
    case choice(socket.assigns.settings.model.choices, params) do
      %{models: [first | _] = models} = choice ->
        # Claude's smallest model, as on the machine's own page.
        model = Enum.find(models, first, &(choice.harness == :claude and &1.id == "haiku"))
        pick = %{pick | harness: choice.harness, profile: choice.profile, model: model.id}
        {:noreply, assign(socket, model: pick)}

      _none ->
        {:noreply, socket}
    end
  end

  def handle_event("pick-model", %{"model" => id}, %{assigns: %{model: %{} = pick}} = socket),
    do: {:noreply, assign(socket, model: %{pick | model: id})}

  def handle_event("save-model", _params, %{assigns: %{model: %{} = pick}} = socket) do
    part = socket.assigns.settings.model
    {:noreply, change(socket, part, picked(pick, "model"))}
  end

  def handle_event("change-images", _params, socket) do
    part = socket.assigns.settings.images
    pick = part |> Map.take([:mode, :harness, :profile]) |> Map.put(:was, part.seen)
    {:noreply, assign(socket, images: pick)}
  end

  def handle_event("pick-images", %{"mode" => mode}, %{assigns: %{images: %{} = pick}} = socket)
      when mode in ["auto", "off"],
      do: {:noreply, assign(socket, images: %{pick | mode: mode, harness: nil, profile: nil})}

  def handle_event("pick-images", params, %{assigns: %{images: %{} = pick}} = socket) do
    case choice(socket.assigns.settings.images.choices, params) do
      nil ->
        {:noreply, socket}

      choice ->
        pick = %{pick | mode: "custom", harness: choice.harness, profile: choice.profile}
        {:noreply, assign(socket, images: pick)}
    end
  end

  def handle_event("save-images", _params, %{assigns: %{images: %{} = images}} = socket) do
    part = socket.assigns.settings.images
    {:noreply, change(socket, part, picked(images, "images"))}
  end

  def handle_event("cancel-pick", _params, socket),
    do: {:noreply, assign(socket, model: nil, images: nil)}

  def handle_event("weight", %{"weight" => weight}, socket),
    do:
      {:noreply, change(socket, socket.assigns.settings.weight, %{set: "weight", weight: weight})}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_info({:mcp_server, :closed}, socket), do: {:noreply, assign(socket, server: nil)}

  def handle_info({:mcp_server, {:closed, :asked}}, socket),
    do: {:noreply, socket |> assign(server: nil) |> read()}

  def handle_info({:mcp_server, {:saved, name}}, %{assigns: %{machine: machine}} = socket) do
    said = "The server #{name} is saved on #{machine}."
    {:noreply, socket |> assign(server: nil) |> put_flash(:info, said) |> read()}
  end

  def handle_info({:mcp_server, {:removed, name}}, %{assigns: %{machine: machine}} = socket) do
    said = %{
      text: "Removed #{name} from #{machine}.",
      undo: "undo-mcp-server",
      undo_value: %{name: name}
    }

    {:noreply, socket |> assign(server: nil) |> put_flash(:info, said) |> read()}
  end

  def handle_info({:github_accounts, :closed}, socket),
    do: {:noreply, socket |> assign(github_open?: false) |> read()}

  def handle_info({:github_accounts, :saved}, %{assigns: %{machine: machine}} = socket),
    do: {:noreply, put_flash(socket, :info, "The GitHub accounts are saved on #{machine}.")}

  def handle_info({:sign_in, :closed}, socket),
    do: {:noreply, socket |> assign(signing: nil) |> read()}

  # That machine reads the account of the login in a moment.
  def handle_info({:sign_in, :done}, socket), do: {:noreply, read(socket)}

  def handle_info(_message, socket), do: {:noreply, socket}

  defp servers(%{assigns: %{settings: %{servers: %{servers: {:ok, servers}}}}}), do: servers
  defp servers(_socket), do: []

  defp login(socket, params), do: choice(socket.assigns.settings.logins, params)

  defp choice(rows, %{"harness" => harness, "profile" => profile}),
    do: Enum.find(rows, &(to_string(&1.harness) == harness and &1.profile == profile))

  defp choice(_rows, _params), do: nil

  defp picked(pick, part), do: pick |> Map.delete(:was) |> Map.put(:set, part)
  defp named(login, params), do: Map.merge(params, Map.take(login, [:harness, :profile]))
  defp key(nil), do: nil
  defp key(%{harness: harness, profile: profile}), do: {harness, profile}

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
      <.settings_page id="linked-settings-page" active={@nav_active}>
        <.page_head title="Settings" back={%{label: "Settings", path: ~p"/settings"}} />
        <.machine_choice machines={@machines} machine={@machine} />
        <%= cond do %>
          <% @why -> %>
            <.empty_state id="linked-settings-away" icon="hero-server-stack">
              {@why}
              <:action>
                <.button id="linked-settings-retry" phx-click="retry">Try again</.button>
              </:action>
            </.empty_state>
          <% @settings == nil -> %>
            <p id="linked-settings-loading" class="flex items-center gap-2 text-body-sm text-graphite">
              <.spinner size="sm" /> Asking {@machine}
            </p>
          <% true -> %>
            <div class="grid max-w-(--o-layout-object) gap-5" aria-busy={to_string(@busy?)}>
              <p id="linked-settings-where" class="text-body-sm text-ink-2">
                What you change here takes effect on {@machine}. Its look, domains, spaces and new
                logins are set there.
                <.link
                  navigate={~p"/instances?#{%{item: @machine}}"}
                  class="underline underline-offset-2 hover:text-ink"
                >
                  Open {@machine}
                </.link>
              </p>
              <.settings_section id="limits-h" title="Limits">
                <.form
                  :let={form}
                  id="limits"
                  for={limit_form(@settings.limits.values, @typed)}
                  phx-change="type_limits"
                  phx-submit="set_limits"
                  class="@container grid gap-4"
                >
                  <.limit_fields
                    form={form}
                    values={@settings.limits.values}
                    wakes_today={@settings.wakes_today}
                    error={@limit_error}
                    now={moved(@settings.limits.values, @typed)}
                  />
                </.form>
              </.settings_section>
              <.settings_section id="programs-h" title="Programs and logins">
                <:help>
                  What is off starts nothing new. What runs on it goes on.
                </:help>
                <.program
                  :for={program <- @settings.programs}
                  program={program}
                  logins={Enum.filter(@settings.logins, &(&1.harness == program.harness))}
                  machine={@machine}
                  marks?={@settings.marks? == true}
                  signs?={@settings.sign_ins != nil}
                  note={@note}
                  mark={@mark}
                />
                <.button
                  :if={match?(%{makes: [_ | _]}, @settings.sign_ins)}
                  id="linked-add-login"
                  intent={:secondary}
                  size="sm"
                  phx-click="add-login"
                  class="justify-self-start"
                >
                  <.icon name="hero-plus-mini" class="size-4" /> Add a login
                </.button>
                <p
                  :if={@settings.sign_ins == nil}
                  id="linked-sign-ins-older"
                  class="text-meta text-graphite"
                >
                  Update Ontic on {@machine} to sign in to its logins from here.
                </p>
                <p
                  :if={@settings.marks? == nil}
                  id="linked-marks-older"
                  class="text-meta text-graphite"
                >
                  Update Ontic on {@machine} to change from here whether a login is for work or personal.
                </p>
              </.settings_section>
              <.settings_section id="model-h" title="Ontic's model">
                <:help>Names new threads and describes projects.</:help>
                <.model_part part={@settings.model} pick={@model} />
              </.settings_section>
              <.settings_section id="images-h" title="Image generation">
                <:help>The login that makes images for agents.</:help>
                <.images_part part={@settings.images} pick={@images} />
              </.settings_section>
              <.settings_section id="weight-h" title="Weight">
                <:help>How strong {@machine} is, for where new work starts.</:help>
                <.segmented
                  id="linked-weight"
                  label={"Weight of " <> @machine}
                  name="weight"
                  value={@settings.weight.weight}
                  on_pick="weight"
                  options={
                    for weight <- ["automatic" | Enum.map(Weight.all(), &to_string/1)],
                        do: %{value: weight, label: String.capitalize(weight)}
                  }
                  class="justify-self-start max-desk:grid max-desk:w-full max-desk:grid-cols-2"
                />
              </.settings_section>
              <.settings_section id="github-h" title="GitHub accounts">
                <:help>With these {@machine} watches pull requests and reads their text.</:help>
                <.github_accounts github={@settings.github} machine={@machine} />
              </.settings_section>
              <.settings_section id="servers-h" title="Local MCP servers">
                <:help>Programs on {@machine} that its agents read with.</:help>
                <.server_list servers={@settings.servers} machine={@machine} />
              </.settings_section>
              <.settings_section id="links-h" title="Linked machines">
                <:help>The machines that {@machine} is linked to.</:help>
                <p :if={!@settings.reach} id="linked-reach-older" class="text-body-sm text-graphite">
                  Update Ontic on {@machine} to see its links and its messages from here.
                </p>
                <ul
                  :if={match?(%{links: [_ | _]}, @settings.reach)}
                  id="linked-links"
                  class="divide-y divide-line"
                >
                  <.link_row
                    :for={link <- @settings.reach.links}
                    link={link}
                    machine={@machine}
                    ask?={@unlink != nil and @unlink.name == link.name}
                  />
                </ul>
              </.settings_section>
              <InstancesComponents.fleet_queue
                :if={@settings.reach}
                outbox={@settings.reach.messages}
                remote_watches={@settings.reach.watches}
                now={DateTime.utc_now()}
                there={@machine}
              />
            </div>
        <% end %>
        <.live_component
          :if={@signing}
          module={SignInSheet}
          id="sign-in-sheet-component"
          program={@signing.program}
          profile={@signing[:profile]}
          signed_in?={@signing[:signed_in?]}
          machine={@machine}
        />
        <.live_component
          :if={@github_open?}
          module={GithubSheet}
          id="github-sheet-component"
          github={@settings.github}
          machine={@machine}
        />
        <.live_component
          :if={@server}
          module={ServerSheet}
          id="mcp-server-sheet-component"
          server={@server.server}
          domains={@settings.servers.domains}
          machine={@machine}
        />
      </.settings_page>
    </Layouts.app>
    """
  end

  attr :machines, :list, required: true, doc: "`OnticWeb.LinkedSettings.machines/0`"
  attr :machine, :string, default: nil, doc: "the linked one that is open, nil on /settings"

  @doc "Whose settings the page shows. With no linked machine to choose it draws nothing."
  def machine_choice(assigns) do
    ~H"""
    <.segmented
      :if={@machines != []}
      id="settings-machine"
      label="Machine"
      size="sm"
      wrap
      value={@machine || ""}
      name="machine"
      on_pick="pick-machine"
      options={[
        %{value: "", label: Instances.name()}
        | Enum.map(@machines, fn {name, _why} -> %{value: name, label: name} end)
      ]}
      class="mb-5 max-w-(--o-layout-object)"
    />
    """
  end

  attr :program, :map, required: true
  attr :logins, :list, required: true
  attr :machine, :string, required: true
  attr :marks?, :boolean, required: true
  attr :signs?, :boolean, required: true
  attr :note, :any, required: true
  attr :mark, :any, required: true

  defp program(assigns) do
    ~H"""
    <article id={"linked-program-#{@program.harness}"} class="min-w-0 border-t border-line pt-3">
      <header class="flex flex-wrap items-center gap-x-3 gap-y-2">
        <h3 class="flex min-w-0 flex-1 items-center gap-2 text-body-sm font-semibold text-ink">
          <.harness_mark harness={@program.harness} class="size-4" />
          {harness_text(@program.harness)}
        </h3>
        <span
          :if={!@program.installed?}
          id={"linked-program-#{@program.harness}-missing"}
          class="text-meta text-graphite"
        >
          Not installed on {@machine}
        </span>
        <OnticWeb.ProgramSwitch.program_switch
          :if={@program.installed?}
          program={%{harness: @program.harness, pick: if(!@program.on?, do: :off)}}
        />
      </header>
      <ul :if={@logins != []} class="mt-2 divide-y divide-line">
        <.login_row
          :for={login <- @logins}
          login={login}
          marks?={@marks?}
          signs?={@signs? and @program.installed?}
          note={if @note[:key] == {login.harness, login.profile}, do: @note}
          mark={if @mark[:key] == {login.harness, login.profile}, do: @mark}
        />
      </ul>
    </article>
    """
  end

  attr :login, :map, required: true
  attr :signs?, :boolean, required: true, doc: "whether the machine takes a sign-in from here"
  attr :marks?, :boolean, required: true, doc: "whether work or personal can be changed from here"
  attr :note, :map, required: true, doc: "what they write as its note, nil while they do not"
  attr :mark, :map, required: true, doc: "the domain they picked, until they say yes, or nil"

  defp login_row(assigns) do
    %{login: login} = assigns

    assigns =
      assign(assigns,
        id: "linked-login-" <> InstancesComponents.profile_key(login.harness, login.profile),
        name: login.account || login.profile
      )

    ~H"""
    <li id={@id} class="grid min-w-0 grid-cols-1 gap-2 py-2.5">
      <div class="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-2">
        <div class="grid min-w-0 flex-1 gap-0.5">
          <p class="flex min-w-0 flex-wrap items-center gap-x-2 gap-y-1 text-body-sm">
            <span class="min-w-0 font-semibold wrap-anywhere text-ink">{@name}</span>
            <.domain_tag :if={!@marks?} domain={@login.domain} />
          </p>
          <p
            :if={@login.signed_in? == false or @login.account}
            class="text-meta wrap-anywhere text-graphite"
          >
            {if @login.signed_in? == false, do: "Not signed in", else: "Profile #{@login.profile}"}
          </p>
        </div>
        <.segmented
          :if={@marks?}
          id={@id <> "-domain"}
          label={"Domain for " <> @name}
          name="domain"
          value={@login.domain}
          on_pick="ask-mark"
          phx-value-harness={@login.harness}
          phx-value-profile={@login.profile}
          options={[%{value: :personal, label: "Personal"}, %{value: :work, label: "Work"}]}
          size="sm"
        />
        <.segmented
          id={@id <> "-switch"}
          label={"Use " <> @name}
          name="login"
          value={if @login.on?, do: "on", else: "off"}
          on_pick="switch-login"
          phx-value-harness={@login.harness}
          phx-value-profile={@login.profile}
          options={[%{value: "off", label: "Off"}, %{value: "on", label: "On"}]}
          size="sm"
        />
      </div>
      <div :if={@mark} id={@id <> "-ask"} role="group" aria-label="Confirm" class="grid gap-2">
        <p class="text-body-sm text-pretty text-ink-2">{mark_words(@mark, @name)}</p>
        <div class="flex flex-wrap items-center justify-end gap-2">
          <.button intent={:tertiary} size="sm" phx-click="cancel-mark">Cancel</.button>
          <.button
            id={@id <> "-mark"}
            intent={:primary}
            size="sm"
            phx-click="save-mark"
            phx-mounted={JS.focus()}
          >
            Use for {@mark.domain}
          </.button>
        </div>
      </div>
      <div :if={!@note} class="flex min-w-0 flex-wrap items-center gap-x-2">
        <p :if={@login.note} id={@id <> "-note"} class="min-w-0 text-meta wrap-anywhere text-ink-2">
          {@login.note}
        </p>
        <.button
          id={@id <> "-edit"}
          intent={:tertiary}
          size="sm"
          class={is_nil(@login.note) && "-ml-3"}
          phx-click="edit-note"
          phx-value-harness={@login.harness}
          phx-value-profile={@login.profile}
        >
          {if @login.note, do: "Edit note", else: "Add note"}
        </.button>
        <.button
          :if={@signs?}
          id={@id <> "-sign-in"}
          intent={:tertiary}
          size="sm"
          phx-click="sign-in"
          phx-value-harness={@login.harness}
          phx-value-profile={@login.profile}
        >
          {if @login.signed_in? == false, do: "Sign in", else: "Sign in again"}
        </.button>
      </div>
      <.form
        :if={@note}
        for={to_form(%{"note" => @note.text})}
        id={@id <> "-form"}
        phx-change="type-note"
        phx-submit="save-note"
        phx-value-harness={@login.harness}
        phx-value-profile={@login.profile}
        class="flex flex-wrap items-center justify-end gap-2"
      >
        <.changed_since
          :if={@note.was != @login.note}
          id={@id <> "-now"}
          now={@login.note || "no note"}
        />
        <div class="min-w-0 grow basis-full desk:basis-56">
          <.input
            name="note"
            id={@id <> "-text"}
            value={@note.text}
            maxlength="500"
            placeholder="Optional note"
            aria-label={"Note for " <> @name}
            phx-mounted={JS.focus()}
          />
        </div>
        <.button type="button" size="sm" intent={:tertiary} phx-click="cancel-note">Cancel</.button>
        <.button
          id={@id <> "-save"}
          type="submit"
          size="sm"
          intent={:secondary}
          phx-disable-with="Saving"
        >
          Save note
        </.button>
      </.form>
    </li>
    """
  end

  attr :github, :map, default: nil
  attr :machine, :string, required: true

  defp github_accounts(%{github: nil} = assigns) do
    ~H"""
    <p id="linked-github-older" class="text-body-sm text-graphite">
      Update Ontic on {@machine} to see its GitHub accounts from here.
    </p>
    """
  end

  defp github_accounts(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center justify-between gap-2">
      <ul class="flex min-w-0 flex-wrap items-center gap-x-4 gap-y-1 text-body-sm">
        <li
          :for={account <- @github.accounts}
          id={"linked-github-#{account.domain}"}
          class="flex min-w-0 items-center gap-2"
        >
          <.domain_tag domain={account.domain} />
          <span class={["min-w-0 break-words", account.login == nil && "text-graphite"]}>
            {account.login || "No account"}
          </span>
        </li>
      </ul>
      <.button
        id="linked-github-change"
        intent={:secondary}
        size="sm"
        phx-click="github-accounts"
        aria-label={"Change the GitHub accounts on " <> @machine}
      >
        Change
      </.button>
    </div>
    """
  end

  attr :servers, :map, default: nil
  attr :machine, :string, required: true

  defp server_list(%{servers: nil} = assigns) do
    ~H"""
    <p id="linked-servers-older" class="text-body-sm text-graphite">
      Update Ontic on {@machine} to see its MCP servers from here.
    </p>
    """
  end

  defp server_list(%{servers: %{servers: {:error, why}}} = assigns) do
    assigns = assign(assigns, :why, why)

    ~H"""
    <.field_error>{@why}</.field_error>
    """
  end

  defp server_list(%{servers: %{servers: {:ok, servers}}} = assigns) do
    assigns = assign(assigns, :list, servers)

    ~H"""
    <ul :if={@list != []} id="linked-servers" class="divide-y divide-line">
      <li :for={server <- @list}>
        <button
          type="button"
          id={"mcp-server-" <> server.name}
          phx-click="mcp-server"
          phx-value-name={server.name}
          class="flex min-h-(--o-row-lg) w-full min-w-0 items-center gap-3 rounded-sm py-2.5 text-left hover:bg-hover"
        >
          <span class="flex min-w-0 flex-1 flex-col gap-1">
            <span class="truncate font-mono text-body-sm font-semibold text-ink">{server.name}</span>
            <span class="flex flex-wrap items-center gap-2 text-meta text-graphite">
              <.domain_tag :for={domain <- server.domains} domain={domain} />
              {length(server.reads)} {if length(server.reads) == 1, do: "read", else: "reads"}
            </span>
          </span>
          <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-icon" />
        </button>
      </li>
    </ul>
    <.button
      id="add-mcp-server"
      intent={:secondary}
      size="sm"
      phx-click="mcp-server"
      class="justify-self-start"
    >
      <.icon name="hero-plus-mini" class="size-4" /> Add a server
    </.button>
    """
  end

  attr :link, :map, required: true
  attr :machine, :string, required: true
  attr :ask?, :boolean, required: true

  defp link_row(assigns) do
    ~H"""
    <li id={"linked-link-" <> @link.name} class="grid min-w-0 grid-cols-1 gap-2 py-2.5">
      <div class="flex min-w-0 flex-wrap items-center gap-x-3 gap-y-2">
        <p class="flex min-w-0 flex-1 flex-wrap items-center gap-x-2 gap-y-1 text-body-sm">
          <span class="min-w-0 font-semibold wrap-anywhere text-ink">{@link.name}</span>
          <.domain_tag :for={domain <- @link.domains} domain={domain} />
        </p>
        <.button
          :if={!@ask?}
          id={"linked-link-#{@link.name}-unlink"}
          intent={:tertiary}
          size="sm"
          phx-click="ask-unlink"
          phx-value-name={@link.name}
        >
          Unlink
        </.button>
      </div>
      <div
        :if={@ask?}
        id={"linked-link-#{@link.name}-ask"}
        role="group"
        aria-label="Confirm"
        class="grid gap-2"
      >
        <p class="text-body-sm text-pretty text-ink-2">{unlink_words(@link, @machine)}</p>
        <div class="flex flex-wrap items-center justify-end gap-2">
          <.button intent={:tertiary} size="sm" phx-click="cancel-unlink">Cancel</.button>
          <.button
            id={"linked-link-#{@link.name}-yes"}
            intent={:primary}
            size="sm"
            phx-click="save-unlink"
            phx-disable-with="Unlinking"
            phx-mounted={JS.focus()}
          >
            Unlink {@link.name}
          </.button>
        </div>
      </div>
    </li>
    """
  end

  defp unlink_words(%{name: name, you?: you?}, machine) do
    if you?,
      do:
        "This is the machine you use now. It can no longer open #{machine}, and you can link it again only on #{machine}.",
      else:
        "#{machine} no longer connects to #{name}, and #{name} can no longer connect there. #{name} keeps its own link until you unlink it there too."
  end

  # What the change does to the open sessions, and how far it goes.
  defp mark_words(%{domain: domain, running: running}, name) do
    sessions =
      case running do
        0 -> "No session is open on it."
        1 -> "1 session is open on it and goes on."
        n -> "#{n} sessions are open on it and go on."
      end

    reads =
      if domain == :work,
        do:
          "From then on, sessions on it read work alone, but keep what they have read. An agent with no project still reads both.",
        else: "From then on, sessions on it read personal things too."

    "#{sessions} #{reads} The mark belongs to the account #{name}, so it changes on every linked machine that is signed in to it."
  end

  attr :part, :map, required: true
  attr :pick, :map, required: true

  defp model_part(assigns) do
    models =
      with %{} = pick <- assigns.pick,
           %{models: models} <-
             Enum.find(assigns.part.choices, &(key(&1) == {pick.harness, pick.profile})),
           do: models,
           else: (_none -> [])

    assigns = assign(assigns, :models, models)

    ~H"""
    <div :if={!@pick} class="flex min-w-0 flex-wrap items-center gap-3">
      <p
        id="linked-model"
        class="flex min-w-0 flex-1 flex-wrap items-center gap-x-2 gap-y-1 text-body-sm"
      >
        <.harness_mark :if={@part.harness} harness={@part.harness} class="size-4" />
        <span class="font-semibold wrap-anywhere text-ink">{@part.label}</span>
        <span class="wrap-anywhere text-graphite">
          {@part.account || @part.profile || "No profile on this machine yet"}
        </span>
        <.lamp_default :if={!@part.saved?} />
      </p>
      <.button
        :if={@part.choices != []}
        id="linked-model-change"
        intent={:secondary}
        size="sm"
        phx-click="change-model"
      >
        Change
      </.button>
    </div>
    <div :if={@pick} class="grid gap-4">
      <.changed_since
        :if={@pick.was != @part.seen}
        id="linked-model-now"
        now={"#{@part.label} #{@part.account || @part.profile}"}
      />
      <.radio_list id="linked-model-login" legend="Runs on">
        <.login_choice
          :for={choice <- @part.choices}
          id="linked-model-login"
          choice={choice}
          checked={key(choice) == {@pick.harness, @pick.profile}}
          pick="pick-login"
        />
      </.radio_list>
      <.radio_list :if={@models != []} id="linked-model-model" legend="Model">
        <.radio_card
          :for={model <- @models}
          id={"linked-model-" <> model.id}
          name="linked-model"
          value={model.id}
          label={model.label}
          checked={model.id == @pick.model}
          in_list
          phx-click={JS.push("pick-model", value: %{model: model.id})}
        />
      </.radio_list>
      <.pick_buttons id="linked-model-save" event="save-model" ready={@pick.profile != nil}>
        Save model
      </.pick_buttons>
    </div>
    """
  end

  attr :part, :map, required: true
  attr :pick, :map, required: true

  defp images_part(assigns) do
    ~H"""
    <div :if={!@pick} class="flex min-w-0 flex-wrap items-center gap-3">
      <p id="linked-images" class="min-w-0 flex-1 text-body-sm font-semibold wrap-anywhere text-ink">
        {images_words(@part)}
      </p>
      <.button id="linked-images-change" intent={:secondary} size="sm" phx-click="change-images">
        Change
      </.button>
    </div>
    <div :if={@pick} class="grid gap-4">
      <.changed_since
        :if={@pick.was != @part.seen}
        id="linked-images-now"
        now={images_words(@part)}
      />
      <.radio_list id="linked-images-login" legend="Makes images with">
        <.radio_card
          id="linked-images-auto"
          name="linked-images-login"
          value="auto"
          label="Auto"
          description={auto_words(@part.auto)}
          checked={@pick.mode == "auto"}
          in_list
          phx-click={JS.push("pick-images", value: %{mode: "auto"})}
        />
        <.login_choice
          :for={choice <- @part.choices}
          id="linked-images-login"
          choice={choice}
          checked={@pick.mode == "custom" and key(choice) == {@pick.harness, @pick.profile}}
          pick="pick-images"
        />
        <.radio_card
          id="linked-images-off"
          name="linked-images-login"
          value="off"
          label="Off"
          description="Agents cannot make images."
          checked={@pick.mode == "off"}
          in_list
          phx-click={JS.push("pick-images", value: %{mode: "off"})}
        />
      </.radio_list>
      <.pick_buttons id="linked-images-save" event="save-images" ready>Save setting</.pick_buttons>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :now, :string, required: true

  # What stands there while they still have an older one open.
  defp changed_since(assigns) do
    ~H"""
    <p id={@id} class="basis-full text-meta font-semibold text-ink-2 wrap-anywhere">
      Changed there since, to {@now}
    </p>
    """
  end

  defp images_words(%{mode: "off"}), do: "Off"
  defp images_words(%{mode: "auto", auto: auto}), do: "Auto. #{auto_words(auto)}"

  defp images_words(%{harness: harness} = part),
    do: "#{harness && harness_text(harness)} #{part.account || part.profile}"

  defp auto_words(nil), do: "No login there can make images yet."
  defp auto_words(auto), do: "Uses #{harness_text(auto.harness)} #{auto.name} now."

  attr :id, :string, required: true
  attr :choice, :map, required: true
  attr :checked, :boolean, required: true
  attr :pick, :string, required: true

  defp login_choice(assigns) do
    ~H"""
    <.radio_card
      id={"#{@id}-#{InstancesComponents.profile_key(@choice.harness, @choice.profile)}"}
      name={@id}
      value={"#{@choice.harness}:#{@choice.profile}"}
      checked={@checked}
      in_list
      phx-click={
        JS.push(@pick,
          value: %{mode: "custom", harness: @choice.harness, profile: @choice.profile}
        )
      }
    >
      <.pair
        harness={@choice.harness}
        profile={@choice.profile}
        account={@choice.account}
        domain={@choice.domain}
      />
    </.radio_card>
    """
  end

  attr :id, :string, required: true
  attr :event, :string, required: true
  attr :ready, :boolean, required: true
  slot :inner_block, required: true

  defp pick_buttons(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center justify-end gap-2">
      <.button intent={:tertiary} size="sm" phx-click="cancel-pick">Cancel</.button>
      <.button
        id={@id}
        intent={:primary}
        size="sm"
        phx-click={@event}
        disabled={!@ready}
        phx-disable-with="Saving"
      >
        {render_slot(@inner_block)}
      </.button>
    </div>
    """
  end

  defp lamp_default(assigns), do: ~H|<span class="text-meta text-graphite">Default</span>|
end
