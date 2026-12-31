defmodule OnticWeb.NewThread do
  @moduledoc "The shared machine and project sheet for New thread."
  use OnticWeb, :live_component

  import OnticWeb.Live.Shell, only: [new_thread_event: 0]
  import OnticWeb.MachineLoad, only: [machine_load: 1]

  alias Ontic.{Domains, Projects}
  alias Ontic.Fleet.{Reach, Remote}
  alias OnticWeb.Glyphs
  alias OnticWeb.DomainFocus
  alias OnticWeb.ThreadLive.Thread

  @doc """
  The machines that a New thread action offers beside this one: all that take a thread, or with
  `pick` on a project those that have it. An action on an agent, and one whose machine is picked
  already, offers none.
  """
  def machines(%{"local" => "true"}), do: []

  def machines(%{"project_id" => id, "pick" => "machine"}) when is_binary(id) do
    with %{} = project <- Projects.get(id, as: :owner),
         do: project |> Remote.hosts() |> Map.keys() |> Enum.sort(),
         else: (_gone -> [])
  end

  def machines(%{"project_id" => id}) when is_binary(id) and id != "", do: []
  def machines(%{"agent" => slug}) when is_binary(slug) and slug != "", do: []
  def machines(_params), do: Remote.thread_machines(DomainFocus.get())

  @impl Phoenix.LiveComponent
  # `machine` is the one picked at a new thread's message field already.
  def update(%{machines: machines} = assigns, socket) do
    socket =
      assign(socket,
        machines: machines,
        instance: nil,
        choices: [],
        error: nil,
        starting: nil,
        project: assigns[:project],
        agent: assigns[:agent],
        anchor: if(assigns[:machine], do: "#new-where", else: "#rail-new-thread")
      )

    case assigns do
      %{machine: name, project: %{there: _slugs}} when is_binary(name) ->
        {:ok, start(socket, name)}

      %{machine: name, agent: %{slug: _slug}} when is_binary(name) ->
        {:ok, start(socket, name)}

      %{machine: name} when is_binary(name) ->
        {:noreply, socket} = handle_event("machine", %{"name" => name}, socket)
        {:ok, socket}

      _ ->
        {:ok, socket}
    end
  end

  def update(assigns, socket),
    do:
      {:ok,
       socket
       |> assign(assigns)
       |> assign_new(:machines, fn -> nil end)
       |> assign_new(:agent, fn -> nil end)
       |> assign_new(:anchor, fn -> "#rail-new-thread" end)}

  @impl Phoenix.LiveComponent
  def handle_event("close", _, socket), do: {:noreply, assign(socket, machines: nil)}

  def handle_event("machine", _params, %{assigns: %{starting: "" <> _}} = socket),
    do: {:noreply, socket}

  def handle_event("machine", %{"name" => name}, %{assigns: %{project: %{there: slugs}}} = socket)
      when is_map_key(slugs, name),
      do: {:noreply, start(socket, name)}

  def handle_event(
        "machine",
        %{"name" => name},
        %{assigns: %{agent: %{}, machines: [name]}} = socket
      ),
      do: {:noreply, start(socket, name)}

  def handle_event("machine", %{"name" => name}, socket) do
    if name in (socket.assigns.machines || []) do
      case Remote.thread_choices(name, DomainFocus.get()) do
        {:ok, []} ->
          refused(
            socket,
            "No threads are available on #{name} in this focus. Check the allowed domains."
          )

        {:ok, choices} ->
          {:noreply, assign(socket, instance: name, choices: choices, error: nil)}

        {:error, reason} ->
          failed(socket, name, reason)
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("back", _, socket),
    do: {:noreply, assign(socket, instance: nil, choices: [], error: nil)}

  def handle_event("create", %{"index" => index}, socket) when is_binary(index) do
    with %{machines: [_ | _], instance: name, choices: choices} <- socket.assigns,
         {i, ""} when i >= 0 <- Integer.parse(index),
         %{} = choice <- Enum.at(choices, i) do
      case Remote.create_thread(name, DomainFocus.get(), choice) do
        {:ok, path} -> {:noreply, push_navigate(socket, to: path)}
        {:error, reason} -> failed(socket, name, reason)
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("create", _, socket), do: {:noreply, socket}

  # The agent or the project is picked already, so its thread opens at once.
  defp start(%{assigns: %{agent: %{slug: slug}}} = socket, name) do
    socket
    |> assign(starting: name, error: nil)
    |> start_async({:start, name}, fn -> Remote.start_agent_thread(name, slug) end)
  end

  defp start(%{assigns: %{project: %{there: slugs} = project}} = socket, name) do
    choice = %{project: slugs[name], name: project.name, domain: project.domain}

    socket
    |> assign(starting: name, error: nil)
    |> start_async({:start, name}, fn -> Remote.create_thread(name, DomainFocus.get(), choice) end)
  end

  @impl Phoenix.LiveComponent
  # Closed while it started, it leads nowhere.
  def handle_async({:start, _name}, _answer, %{assigns: %{machines: nil}} = socket),
    do: {:noreply, socket}

  def handle_async({:start, _name}, {:ok, {:ok, path}}, socket),
    do: {:noreply, push_navigate(socket, to: path)}

  def handle_async({:start, name}, answer, socket) do
    reason = with {:ok, {:error, reason}} <- answer, do: reason
    socket |> assign(starting: nil) |> failed(name, reason)
  end

  defp title(_project, %{name: name}), do: "New thread with " <> name
  defp title(%{name: name}, _agent), do: "New thread in " <> name
  defp title(_project, _agent), do: "Machine"

  defp refused(socket, text), do: {:noreply, assign(socket, error: {:refused, text})}
  defp failed(socket, _name, {:refused, text}), do: refused(socket, text)

  defp failed(socket, name, :updating),
    do: refused(socket, "Update Ontic on #{name} to start threads there.")

  defp failed(socket, name, reason) do
    text =
      if reason == :timeout,
        do: "#{name} did not answer in time.",
        else: Reach.why(name, "#{name} is offline. Check its connection.")

    {:noreply, assign(socket, error: {:failed, text})}
  end

  @doc """
  What a new thread's message field can choose from, read as the thread opens:
  the projects in focus and the linked machines that take a thread. Nil once the
  thread has a name, which its first message gives it.
  """
  def places(%Thread{record: %{title: nil, archived_at: nil}}) do
    focus = DomainFocus.get()

    projects =
      for p <- Projects.list(as: :owner),
          Remote.in_focus?(p.domain, focus),
          do: Map.take(p, [:id, :name, :domain])

    %{projects: projects, machines: Remote.thread_machines(focus)}
  end

  def places(_thread), do: nil

  @doc """
  Where a new thread runs, over its message field (ontic.web.threads.req.new_where):
  its project, its login and its machine, each a tap from another, and a line when
  the project and the login do not fit. A pick opens another new thread there and
  the text comes along. On the desk the model switch in the field names the login.
  """
  attr :project, :map, default: nil, doc: "its project's id, name and domain"
  attr :login, :map, required: true, doc: "harness, profile, account and domain"
  attr :machine, :string, required: true
  attr :places, :map, default: nil, doc: "`places/1`; nil on a linked machine's thread"
  attr :fits, :boolean, default: true, doc: "whether the login fits the project"

  def where(assigns) do
    ~H"""
    <div id="new-where" class="grid min-w-0 grid-cols-1">
      <div class="flex min-w-0 flex-wrap items-center desk:gap-1 desk:px-1">
        <.menu :if={@places} id="new-where-project" label="Project" up class="min-w-0">
          <:trigger
            label={"Project: " <> project_name(@project)}
            class={where_class()}
            chevron="hero-chevron-down-micro"
          >
            <.where_project project={@project} />
          </:trigger>
          <:item
            id="new-where-project-none"
            checked={@project == nil}
            on_pick={JS.push(new_thread_event(), value: %{local: "true"})}
          >
            <span class="whitespace-nowrap">No project</span>
          </:item>
          <:item
            :for={project <- @places.projects}
            id={"new-where-project-" <> project.id}
            checked={@project != nil and project.id == @project.id}
            on_pick={JS.push(new_thread_event(), value: %{project_id: project.id, local: "true"})}
          >
            <Glyphs.kind_glyph kind={:project} class="size-4 shrink-0" />
            <span class="max-w-48 truncate whitespace-nowrap">{project.name}</span>
            <.domain_tag :if={project.domain} domain={project.domain} class="ml-auto shrink-0" />
          </:item>
        </.menu>
        <button
          :if={!@places}
          id="new-where-project-button"
          type="button"
          phx-click={new_thread_event()}
          phx-value-machine={@machine}
          aria-label={"Project: " <> project_name(@project)}
          class={where_class()}
        >
          <.where_project project={@project} />
          <.icon name="hero-chevron-down-micro" class="size-4 shrink-0 text-icon" />
        </button>
        <button
          :if={is_binary(@login[:profile]) and @login[:harness] != :antigravity}
          id="new-where-login"
          type="button"
          phx-click={JS.dispatch("click", to: "#composer-model-picker-button")}
          aria-label={"Login: " <> (@login[:account] || @login.profile)}
          class={[where_class(), @places && "desk:hidden"]}
        >
          <.profile_tag
            profile={@login.profile}
            account={@login[:account]}
            domain={@login[:domain]}
            class="min-w-0 truncate"
          />
        </button>
        <.menu
          :if={@places && @places.machines != []}
          id="new-where-machine"
          label="Machine"
          up
          class="shrink-0"
        >
          <:trigger
            label={"Machine: " <> @machine}
            class={where_class()}
            chevron="hero-chevron-down-micro"
          >
            <.instance_tag name={@machine} />
          </:trigger>
          <:item id="new-where-machine-here" checked>
            <.instance_tag name={@machine} class="shrink-0" />
            <span class="whitespace-nowrap">This machine</span>
            <.machine_load name={@machine} />
          </:item>
          <:item
            :for={name <- @places.machines}
            id={"new-where-machine-" <> name}
            on_pick={JS.push(new_thread_event(), value: %{machine: name})}
          >
            <.instance_tag name={name} />
            <.machine_load name={name} />
          </:item>
          <:note>The figure is a machine's load against its cores.</:note>
        </.menu>
        <.instance_tag :if={@places && @places.machines == []} name={@machine} />
        <button
          :if={!@places}
          id="new-where-machine-button"
          type="button"
          phx-click={new_thread_event()}
          aria-label={"Machine: " <> @machine}
          class={where_class()}
        >
          <.instance_tag name={@machine} />
          <.icon name="hero-chevron-down-micro" class="size-4 shrink-0 text-icon" />
        </button>
      </div>
      <p
        :if={!@fits}
        id="new-where-warning"
        role="status"
        class="flex items-start gap-1.5 px-2 pb-1 text-meta font-semibold text-ink"
      >
        <.icon name="hero-exclamation-triangle-micro" class="mt-0.5 size-4 shrink-0" />
        <span class="min-w-0">
          {@project.name} is {domain_word(@project.domain)}, but this login is {domain_word(
            @login.domain
          )}.
        </span>
      </p>
    </div>
    """
  end

  attr :project, :map, required: true

  defp where_project(assigns) do
    ~H"""
    <Glyphs.kind_glyph kind={:project} class="size-4 shrink-0" />
    <span class="min-w-0 truncate">{project_name(@project)}</span>
    <.domain_mark :if={@project && @project.domain} domain={@project.domain} />
    """
  end

  defp project_name(nil), do: "No project"
  defp project_name(%{name: name}), do: name

  defp where_class,
    do:
      "flex h-8 max-w-full min-w-0 cursor-pointer items-center gap-1.5 rounded-md px-2 text-meta font-semibold text-ink-2 max-desk:gap-1 max-desk:px-1.5 transition-colors duration-(--o-dur-fast) enabled:hover:bg-hover enabled:hover:text-ink aria-expanded:bg-hover max-desk:h-(--o-hit)"

  @doc "Whether a thread's login fits its project. A chat with no project fits any."
  def fits?(%Thread{project: %{} = project, runs: %{harness: harness, profile: profile}}),
    do: Domains.fits?(project, {harness, profile})

  def fits?(_thread), do: true

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.sheet
        :if={@machines}
        id={@id <> "-sheet"}
        width={:panel}
        anchor={@anchor}
        follow
        pad={false}
        class="max-desk:max-h-11/12 gap-3 px-4 pb-safe-sheet desk:p-3.5"
        align={:start}
        aria-label="New thread"
        role="dialog"
        close={JS.push("close", target: @myself)}
      >
        <%= if @instance do %>
          <div class="flex shrink-0 items-center gap-2">
            <.button type="button" intent={:tertiary} phx-click="back" phx-target={@myself}>
              <.icon name="hero-chevron-left-mini" class="size-4" /> Machine
            </.button>
            <.instance_tag
              name={@instance}
              class="min-w-0 shrink! text-start whitespace-normal wrap-anywhere"
            />
          </div>
          <div
            id="new-thread-choices"
            phx-hook=".Opens"
            class="grid min-h-0 grid-cols-1 gap-3 overflow-y-auto"
          >
            <.button
              :for={{choice, i} <- Enum.with_index(@choices)}
              type="button"
              id={"new-thread-choice-#{i}"}
              intent={:tertiary}
              aria-label={"#{choice.name}, #{domain_word(choice.domain)}"}
              phx-click="create"
              phx-value-index={i}
              phx-target={@myself}
              phx-disable-with="Opening…"
              class="w-full justify-start gap-2 text-start"
            >
              <.domain_mark domain={choice.domain} />
              <span class="min-w-0 truncate">{choice.name}</span>
            </.button>
          </div>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".Opens">
            // The other machine's thread opens empty, so the composer there
            // needs to hear that New opened it (thread_components' bring).
            export default {
              mounted() {
                this.el.addEventListener("click", event => {
                  if (event.target.closest("button")) sessionStorage.setItem("ontic:new-remote", Date.now())
                })
              }
            }
          </script>
        <% else %>
          <h2 class="px-3 py-2 text-body font-semibold wrap-anywhere">
            {title(@project, @agent)}
          </h2>
          <div
            id="new-thread-machines"
            phx-hook={(@project || @agent) && ".Opens"}
            class="grid min-h-0 grid-cols-1 gap-3 overflow-y-auto"
          >
            <.button
              :if={@project[:id] || !(@project || @agent)}
              type="button"
              intent={:tertiary}
              id="new-thread-local"
              class="w-full justify-start gap-2"
              phx-click={
                JS.push("close", target: @myself)
                |> JS.push(new_thread_event(),
                  value:
                    Map.merge(
                      %{local: "true"},
                      if(@project, do: %{project_id: @project.id}, else: %{})
                    )
                )
              }
            >
              <.instance_tag
                name={Ontic.Instances.name()}
                class="min-w-0 shrink! text-start whitespace-normal wrap-anywhere"
              /> This machine <.machine_load name={Ontic.Instances.name()} />
            </.button>
            <.button
              :for={name <- @machines}
              type="button"
              intent={:tertiary}
              id={"new-thread-peer-#{name}"}
              class="w-full justify-start"
              disabled={@starting != nil}
              phx-click="machine"
              phx-target={@myself}
              phx-value-name={name}
            >
              <.instance_tag
                name={name}
                class="min-w-0 shrink! text-start whitespace-normal wrap-anywhere"
              />
              <.machine_load name={name} />
              <.spinner :if={@starting == name} size="sm" class="ml-auto" />
            </.button>
            <div :if={!(@project || @agent)} class="border-t border-line pt-2">
              <.button
                type="button"
                intent={:tertiary}
                id="new-thread-import-cli"
                class="w-full justify-start gap-2"
                phx-click={
                  JS.push("close", target: @myself)
                  |> JS.dispatch("ontic:open-import-cli")
                }
              >
                <.icon name="hero-inbox-arrow-down-mini" class="size-4 text-icon" />
                Import CLI session
              </.button>
            </div>
          </div>
        <% end %>
        <%= case @error do %>
          <% {:refused, text} -> %>
            <.refusal id="new-thread-refused">{text}</.refusal>
          <% {:failed, text} -> %>
            <.failure
              id="new-thread-failed"
              failure={%{what: "New thread", error: text, modules: ["Ontic.Fleet.Remote"]}}
            >
              {text}
            </.failure>
          <% nil -> %>
        <% end %>
      </.sheet>
    </div>
    """
  end
end
