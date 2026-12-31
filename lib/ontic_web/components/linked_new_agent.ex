defmodule OnticWeb.Components.LinkedNewAgent do
  @moduledoc """
  New agent on a linked machine (ontic.agents.linked_pages): its name, kind and project, and the
  fields of Edit agent there (`OnticWeb.Components.LinkedAgentFields`). That machine makes the
  agent, and its page opens here.

  Closing sends the page `{:new_linked_agent, :closed, instance}`, or `:gone` when that machine
  lets this one in no more. A close with something typed asks first.
  """
  use OnticWeb, :live_component

  import OnticWeb.Components.LinkedAgentFields, only: [definition_fields: 1]
  import OnticWeb.Components.Marks, only: [domain_word: 1, instance_tag: 1]

  alias Ontic.Fleet.Remote
  alias OnticWeb.Components.LinkedAgentFields
  alias OnticWeb.ThreadLive.RemoteAgent

  @fields ~w(name kind project instructions login model effort permission)

  @impl Phoenix.LiveComponent
  def mount(socket) do
    {:ok,
     assign(socket, choices: nil, form: %{}, first: %{}, busy: nil, leaving?: false, error: nil)}
  end

  @impl Phoenix.LiveComponent
  def update(%{instance: instance}, %{assigns: %{instance: instance}} = socket),
    do: {:ok, socket}

  def update(assigns, socket), do: {:ok, socket |> assign(assigns) |> load()}

  defp load(%{assigns: %{instance: instance}} = socket) do
    socket
    |> assign(busy: :load, error: nil)
    |> start_async(:load, fn -> RemoteAgent.load_new(instance) end)
  end

  @impl Phoenix.LiveComponent
  def handle_event("change", params, socket), do: {:noreply, change(socket, params)}

  def handle_event("pick_permission", %{"permission" => permission}, socket)
      when permission in ~w(run_free ask),
      do: {:noreply, change(socket, %{"permission" => permission})}

  def handle_event("create", params, %{assigns: %{busy: nil, choices: %{}}} = socket) do
    %{assigns: %{instance: instance, form: form}} = socket = change(socket, params)

    {:noreply,
     socket
     |> assign(busy: :create, error: nil)
     |> start_async(:create, fn -> RemoteAgent.create(instance, form) end)}
  end

  def handle_event("reload", _params, %{assigns: %{busy: nil}} = socket),
    do: {:noreply, load(socket)}

  def handle_event("stay", _params, socket), do: {:noreply, assign(socket, leaving?: false)}
  def handle_event("discard", _params, socket), do: {:noreply, close(socket, :closed)}

  def handle_event("close", _params, %{assigns: %{leaving?: false} = now} = socket)
      when now.form != now.first,
      do: {:noreply, assign(socket, leaving?: true)}

  def handle_event("close", _params, socket), do: {:noreply, close(socket, :closed)}
  def handle_event(_busy, _params, socket), do: {:noreply, socket}

  defp close(socket, why) do
    send(self(), {:new_linked_agent, why, socket.assigns.instance})
    socket
  end

  defp change(%{assigns: %{choices: nil}} = socket, _params), do: socket

  defp change(%{assigns: %{choices: choices, form: was}} = socket, params) do
    form = LinkedAgentFields.change(was, Map.take(params, @fields), choices)
    assign(socket, form: form, leaving?: false)
  end

  @impl Phoenix.LiveComponent
  def handle_async(:load, {:ok, {:ok, choices}}, socket) do
    first = %{
      "name" => "",
      "kind" => "chat",
      "project" => "",
      "instructions" => "",
      "login" => choices.login,
      "model" => choices.model,
      "effort" => "",
      "permission" => to_string(choices.permission)
    }

    {:noreply, assign(socket, choices: choices, form: first, first: first, busy: nil)}
  end

  def handle_async(:create, {:ok, {:ok, slug}}, %{assigns: now} = socket) do
    {:noreply,
     socket
     |> put_flash(:info, "Created #{String.trim(now.form["name"])} on #{now.instance}.")
     |> push_navigate(to: Remote.agent_path(now.instance, slug))}
  end

  def handle_async(_name, {:ok, :gone}, socket), do: {:noreply, close(socket, :gone)}

  def handle_async(_name, {:ok, {:error, words}}, socket),
    do: {:noreply, assign(socket, busy: nil, error: words)}

  def handle_async(_name, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, busy: nil, error: "Ontic could not do that. Try again.")}

  defp projects(projects),
    do: [{"No project", ""} | for(p <- projects, do: {named(p), p.id})]

  defp named(%{name: name, domain: nil}), do: name
  defp named(%{name: name, domain: domain}), do: "#{name}, #{domain_word(domain)}"

  attr :id, :string, required: true
  attr :instance, :string, required: true

  @impl Phoenix.LiveComponent
  def render(assigns) do
    ~H"""
    <div id={@id} class="contents">
      <.sheet
        id="new-linked-agent"
        width={:panel}
        desk={:dialog}
        detents={[:large]}
        pad={false}
        role="dialog"
        aria-labelledby="new-linked-agent-title"
        back={@form != @first and not @leaving?}
        close={JS.push("close", target: @myself)}
      >
        <header class="flex shrink-0 items-center gap-2 border-b border-line px-4 py-3">
          <div class="min-w-0 flex-1">
            <h2
              id="new-linked-agent-title"
              class="truncate text-body leading-body-sm font-semibold text-ink"
            >
              New agent
            </h2>
            <p class="flex min-w-0 items-center gap-1.5 text-meta text-graphite">
              On <.instance_tag name={@instance} class="min-w-0" />
            </p>
          </div>
          <.icon_button
            id="new-linked-agent-close"
            icon="hero-x-mark"
            label="Close"
            phx-click="close"
            phx-target={@myself}
            class="-mr-2"
          />
        </header>
        <form
          :if={@choices}
          id="new-linked-agent-form"
          phx-change="change"
          phx-submit="create"
          phx-target={@myself}
          phx-hook="LeaveGuard"
          data-leave="Leave and lose the new agent?"
          class="flex min-h-0 flex-1 flex-col"
        >
          <div class="grid min-h-0 flex-1 grid-cols-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 py-3">
            <div>
              <label
                for="new-linked-agent-name"
                class="mb-1 block text-meta font-semibold text-ink"
              >
                Name
              </label>
              <.input
                bare
                id="new-linked-agent-name"
                name="name"
                value={@form["name"]}
                data-saved=""
                autocomplete="off"
                phx-debounce="200"
              />
            </div>
            <div class="grid grid-cols-2 gap-3">
              <.picker
                id="new-linked-agent-kind"
                name="kind"
                label="Kind"
                value={@form["kind"]}
                options={[{"Chat agent", "chat"}, {"Worker template", "worker_template"}]}
                class=""
                label_class="mb-1 block text-meta font-semibold text-ink"
              />
              <.picker
                id="new-linked-agent-project"
                name="project"
                label="Project"
                value={@form["project"]}
                options={projects(@choices.projects)}
                class=""
                label_class="mb-1 block text-meta font-semibold text-ink"
              />
            </div>
            <.definition_fields
              id="new-linked-agent"
              form={@form}
              choices={@choices}
              target={@myself}
            />
            <p id="new-linked-agent-note" class="text-caption text-graphite">
              It starts with the Ontology and Status tools. More tools, skills, MCP servers and a new project are on {@instance}.
            </p>
          </div>
          <footer class="grid shrink-0 gap-3 border-t border-line px-4 pt-3 pb-safe-sheet desk:pb-3">
            <.refusal :if={@error} id="new-linked-agent-error">{@error}</.refusal>
            <div class="flex items-center justify-end gap-2">
              <%= if @leaving? do %>
                <p id="new-linked-agent-leaving" role="alert" class="mr-auto text-meta text-ink">
                  Close and lose the new agent?
                </p>
                <.button
                  id="new-linked-agent-stay"
                  type="button"
                  intent={:tertiary}
                  phx-click="stay"
                  phx-target={@myself}
                >
                  Keep editing
                </.button>
                <.button
                  id="new-linked-agent-discard"
                  type="button"
                  intent={:secondary}
                  phx-click="discard"
                  phx-target={@myself}
                >
                  Discard
                </.button>
              <% else %>
                <.button
                  id="new-linked-agent-create"
                  type="submit"
                  intent={:primary}
                  disabled={String.trim(@form["name"]) == "" or @busy != nil}
                >
                  {if @busy == :create, do: "Creating", else: "Create agent"}
                </.button>
              <% end %>
            </div>
          </footer>
        </form>
        <div :if={!@choices} class="grid gap-3 px-4 py-4 pb-safe-sheet">
          <p :if={!@error} role="status" class="text-body-sm text-graphite">
            Asking {@instance}.
          </p>
          <.refusal :if={@error} id="new-linked-agent-error">{@error}</.refusal>
          <.button
            :if={@error}
            id="new-linked-agent-again"
            type="button"
            intent={:secondary}
            class="justify-self-start"
            phx-click="reload"
            phx-target={@myself}
          >
            Retry
          </.button>
        </div>
      </.sheet>
    </div>
    """
  end
end
