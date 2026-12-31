defmodule OnticWeb.LinkedAgentLive do
  @moduledoc """
  The page of an agent on a linked machine, /instances/:instance/agents/:slug
  (ontic.agents.linked_pages): its instructions, tools, skills, MCP servers, what it runs on, its
  permission, its threads and its versions, as that machine answers them now. Edit agent opens
  the sheet of a linked thread (`OnticWeb.Components.LinkedAgentSheet`), and an earlier version
  comes back with Restore. Both are saved there.
  """
  use OnticWeb, :live_view

  import OnticWeb.AgentComponents, only: [card: 1, held_tools: 2]
  import OnticWeb.ShellComponents, only: [badge: 1, lamp: 1, page: 1, page_head: 1]

  alias Ontic.Agents.Icon
  alias Ontic.Fleet.Remote
  alias Ontic.Harness.Models
  alias OnticWeb.AgentLive.Diff
  alias OnticWeb.Components.LinkedAgentSheet
  alias OnticWeb.LinkedAgents
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadLive.RemoteAgent

  @impl Phoenix.LiveView
  def mount(_params, _session, socket),
    do:
      {:ok,
       assign(socket,
         instance: nil,
         slug: nil,
         agent: nil,
         error: nil,
         open: %{},
         editing: false,
         restoring: nil
       )}

  @impl Phoenix.LiveView
  def handle_params(%{"instance" => instance, "slug" => slug}, _uri, socket) do
    {:noreply,
     socket
     |> assign(instance: instance, slug: slug, agent: nil, error: nil, open: %{}, said: nil)
     |> assign(editing: false, restoring: nil)
     |> read()}
  end

  defp read(%{assigns: %{instance: instance, slug: slug}} = socket) do
    if connected?(socket),
      do:
        start_async(socket, {:agent, instance, slug}, fn ->
          LinkedAgents.read_page(instance, slug)
        end),
      else: socket
  end

  @impl Phoenix.LiveView
  def handle_event("retry", _params, socket),
    do: {:noreply, socket |> assign(error: nil) |> read()}

  def handle_event("show_versions", _params, %{assigns: %{agent: %{next: next}} = now} = socket)
      when is_integer(next) do
    %{instance: instance, slug: slug} = now

    {:noreply,
     socket
     |> assign(said: nil)
     |> start_async({:versions, instance, slug, next}, fn ->
       LinkedAgents.read_versions(instance, slug, next)
     end)}
  end

  def handle_event("toggle_version_diff", %{"n" => value}, %{assigns: %{agent: %{}}} = socket) do
    %{instance: instance, slug: slug, open: open} = socket.assigns

    case Integer.parse(value) do
      {n, ""} when is_map_key(open, n) ->
        {:noreply, assign(socket, open: Map.delete(open, n))}

      {n, ""} when n > 1 ->
        {:noreply,
         socket
         |> assign(said: nil)
         |> start_async({:changes, instance, slug, n}, fn ->
           LinkedAgents.read_changes(instance, slug, n)
         end)}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event("edit", _params, %{assigns: %{agent: %{edits?: true}}} = socket),
    do: {:noreply, assign(socket, editing: true)}

  def handle_event(
        "restore",
        %{"n" => value},
        %{assigns: %{agent: %{edits?: true, version: version}, restoring: nil}} = socket
      ) do
    %{instance: instance, slug: slug} = socket.assigns

    case Integer.parse(value) do
      {n, ""} ->
        {:noreply,
         socket
         |> assign(said: nil, restoring: n)
         |> start_async({:restore, instance, slug, n}, fn ->
           RemoteAgent.save(instance, {:agent, slug}, %{"restore" => n, "version" => version})
         end)}

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  # The sheet is closed, and what it saved is on the page then.
  @impl Phoenix.LiveView
  def handle_info(:edit_agent_closed, socket),
    do: {:noreply, socket |> assign(editing: false) |> read()}

  def handle_info(:edit_agent_gone, socket),
    do: {:noreply, socket |> assign(editing: false, said: no_more(socket)) |> read()}

  def handle_info(_message, socket), do: {:noreply, socket}

  # An answer for a page that was left is dropped.
  @impl Phoenix.LiveView
  def handle_async(asked, answer, socket) do
    answer = with {:exit, _reason} <- answer, do: {:ok, {:error, :timeout}}

    if elem(asked, 1) == socket.assigns.instance and elem(asked, 2) == socket.assigns.slug,
      do: {:noreply, answered(asked, elem(answer, 1), socket)},
      else: {:noreply, socket}
  end

  defp answered({:agent, _instance, _slug}, {:ok, agent}, socket),
    do: assign(socket, agent: agent, error: nil)

  # What was read stays when a later read fails, but not when that machine shows it no more.
  defp answered({:agent, _instance, _slug}, {:error, why}, socket) do
    if socket.assigns.agent == nil or LinkedAgents.gone?(why),
      do: assign(socket, agent: nil, error: why, open: %{}, said: nil, editing: false),
      else: unread(socket, why, "what it is now is")
  end

  defp answered({:restore, _instance, _slug, n}, answer, socket) do
    said =
      case answer do
        {:saved, now, _agent} -> "Restored v#{n} as v#{now}."
        {:stale, now} -> "It changed there and is at v#{now} now. Nothing was restored."
        {:error, words} when is_binary(words) -> words
        :gone -> no_more(socket)
        _no_answer -> "#{socket.assigns.instance} did not answer. Look again before you try."
      end

    socket |> assign(said: said, restoring: nil) |> read()
  end

  defp answered({:versions, _instance, _slug, from}, {:ok, more}, socket) do
    case socket.assigns.agent do
      %{next: ^from, versions: versions} = agent ->
        assign(socket, agent: %{agent | versions: versions ++ more.versions, next: more.next})

      _read_already ->
        socket
    end
  end

  defp answered({:changes, _instance, _slug, n}, {:ok, lines}, socket),
    do: update(socket, :open, &Map.put(&1, n, lines))

  # Only the version may be gone, so the page asks for the agent again.
  defp answered(_asked, {:error, why}, socket) do
    socket = unread(socket, why, "that is")
    if LinkedAgents.gone?(why), do: read(socket), else: socket
  end

  defp unread(socket, why, what),
    do: assign(socket, said: LinkedAgents.why(why, socket.assigns.instance, what))

  defp no_more(socket),
    do: "#{socket.assigns.instance} lets this agent be changed only there now. Nothing was saved."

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
      <.page id="linked-agent-page" width={:work}>
        <.page_head crumbs={@crumbs} title={(@agent && @agent.name) || @slug}>
          <:description>
            <span class="flex flex-wrap items-center gap-2">
              <.instance_tag id="linked-agent-instance" name={@instance} />
              <span :if={@agent}>{about(@agent)}</span>
            </span>
          </:description>
          <:actions :if={@agent && (@agent.edits? || @agent.chats? || chats?(@agent))}>
            <.button
              :if={@agent.edits?}
              id="linked-agent-edit"
              intent={:secondary}
              phx-click="edit"
              aria-haspopup="dialog"
            >
              Edit agent
            </.button>
            <.button
              :if={@agent.chats?}
              id="linked-agent-new-thread"
              intent={:secondary}
              phx-click={
                JS.push(Shell.new_thread_event(),
                  value: %{machine: @instance, agent: @slug, name: @agent.name}
                )
              }
            >
              New thread
            </.button>
            <.button
              :if={chats?(@agent)}
              id="linked-agent-chat"
              intent={:primary}
              navigate={Remote.thread_path(@instance, @slug)}
              class="max-w-full whitespace-normal! wrap-anywhere"
            >
              <.icon name="hero-chat-bubble-left-right-mini" class="size-4 shrink-0" />
              Chat with {@agent.name}
            </.button>
          </:actions>
        </.page_head>
        <p
          :if={!@agent and !@error}
          id="linked-agent-loading"
          class="flex items-center gap-2 text-body-sm text-graphite"
          aria-busy="true"
        >
          <.spinner size="sm" /> Asking {@instance}
        </p>
        <.empty_state :if={@error} id="linked-agent-away" icon="hero-server-stack">
          {error(@error, @instance, @slug)}
          <:action :if={@error != :updating and !LinkedAgents.gone?(@error)}>
            <.button id="linked-agent-retry" intent={:secondary} phx-click="retry">
              Try again
            </.button>
          </:action>
        </.empty_state>
        <.body :if={@agent} agent={@agent} instance={@instance} open={@open} said={@said} />
      </.page>
      <.live_component
        :if={@editing}
        module={LinkedAgentSheet}
        id="linked-agent"
        instance={@instance}
        thread={{:agent, @slug}}
        own_picks={false}
      />
    </Layouts.app>
    """
  end

  attr :agent, :map, required: true
  attr :instance, :string, required: true
  attr :open, :map, required: true
  attr :said, :string, default: nil

  defp body(assigns) do
    assigns = assign(assigns, runs: assigns.agent.runs || %{})

    ~H"""
    <div id="linked-agent-summary" class="-mt-1 mb-5 flex flex-wrap items-center gap-x-3 gap-y-2">
      <.agent_mark mark={Icon.mark_for(@agent)} size={40} />
      <.runs_on {@runs} id="linked-agent-runs" variant={:tags} />
      <.badge :if={@agent.blueprint} tone={:quiet}>{@agent.blueprint}</.badge>
      <.lamp :if={@agent.archived?} id="linked-agent-archived" kind="quiet" variant={:text}>
        Archived
      </.lamp>
    </div>
    <div class="grid grid-cols-1 items-start gap-4 xl:grid-cols-3">
      <div class="grid min-w-0 grid-cols-1 gap-4 xl:col-span-2">
        <.card id="linked-agent-instructions" title="Instructions">
          <div
            :if={@agent.instructions != ""}
            id="linked-agent-instructions-text"
            tabindex="0"
            role="region"
            aria-label="Instructions"
            class="max-h-96 overflow-y-auto text-body-sm leading-text whitespace-pre-wrap wrap-anywhere text-ink"
            phx-no-format
          >{@agent.instructions}</div>
          <p :if={@agent.instructions == ""} class="text-body-sm text-graphite">
            No instructions.
          </p>
        </.card>
        <.card id="linked-agent-threads" title="Threads">
          <p :if={@agent.threads.rows == []} class="text-body-sm text-graphite">
            No open threads run this agent.
          </p>
          <ul :if={@agent.threads.rows != []} class="-mx-2 grid">
            <li :for={thread <- @agent.threads.rows}>
              <.link
                navigate={Remote.thread_path(@instance, thread.id)}
                class="flex min-h-(--o-hit) items-center rounded-sm px-2 text-body-sm font-semibold text-ink hover:bg-hover desk:min-h-(--o-control-sm)"
              >
                <span class="truncate">{thread.title || "New thread"}</span>
              </.link>
            </li>
          </ul>
          <p :if={@agent.threads.more > 0} class="mt-2 text-meta text-graphite">
            {@agent.threads.more} older on {@instance}.
          </p>
        </.card>
        <.card id="linked-agent-tools" title="Tools, skills and MCP servers">
          <dl class="grid gap-4">
            <.names
              label="Tools"
              names={@agent.tools && held_tools(@agent.tools, @agent.tools_off)}
              none="No tools of Ontic."
            />
            <.names label="Skills" names={@agent.skills} none="No skills." />
            <.names label="MCP servers" names={@agent.mounts} none="No MCP servers." />
          </dl>
          <p :if={!@agent.builtin_tools} class="mt-4 text-body-sm text-ink">
            The program's own tools are off.
          </p>
        </.card>
        <.card id="linked-agent-settings" title="Runs on">
          <dl class="grid gap-2 text-body-sm">
            <.fact :if={@runs[:model]} label="Model">
              {Models.label(@runs.model)}
            </.fact>
            <.fact label="Effort">{Models.effort_label(@runs[:effort])}</.fact>
            <.fact :if={@runs[:profile]} label="Login">{@runs.account || @runs.profile}</.fact>
            <.fact :if={@agent.instance} label="Preferred host">{@agent.instance}</.fact>
            <.fact :if={@runs[:permission]} label="Permission">
              {Diff.permission(@runs.permission)}
            </.fact>
          </dl>
          <ul
            :if={(lines = Diff.autonomy_lines(@agent.autonomy)) != []}
            id="linked-agent-autonomy"
            class="mt-4 grid gap-1 border-t border-line pt-4 text-body-sm text-ink"
          >
            <li :for={line <- lines}>{line}</li>
          </ul>
        </.card>
        <p id="linked-agent-rest" class="px-1 text-meta text-graphite">
          Its standing loops, what it was sent and your own MCP servers for it are on {@instance}.
          <span :if={@agent.edits? == nil}>
            To change it from here, update Ontic on {@instance}.
          </span>
        </p>
      </div>
      <.card id="linked-agent-history" title="Version history" class="min-w-0">
        <p :if={@said} id="linked-agent-said" role="status" class="mb-3 text-body-sm text-ink">
          {@said}
        </p>
        <Diff.version_list
          versions={@agent.versions}
          current={@agent.version}
          open={@open}
          restore?={@agent.edits? == true}
        />
        <.button
          :if={@agent.next}
          id="versions-more"
          intent={:secondary}
          phx-click="show_versions"
          class="mt-3 w-full desk:w-auto"
        >
          Show older versions
        </.button>
      </.card>
    </div>
    """
  end

  attr :label, :string, required: true
  attr :names, :list, required: true, doc: "nil when that machine did not say"
  attr :none, :string, required: true

  defp names(assigns) do
    ~H"""
    <div :if={@names}>
      <dt class="mb-1.5 text-meta font-semibold text-graphite">{@label}</dt>
      <dd :if={@names == []} class="text-body-sm text-graphite">{@none}</dd>
      <dd :if={@names != []} class="flex flex-wrap gap-1.5">
        <span
          :for={name <- @names}
          class="rounded-xs bg-well px-2 py-0.5 text-caption font-semibold wrap-anywhere text-ink-2"
        >
          {name}
        </span>
      </dd>
    </div>
    """
  end

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp fact(assigns) do
    ~H"""
    <div class="flex gap-4">
      <dt class="w-28 shrink-0 text-graphite">{@label}</dt>
      <dd class="min-w-0 wrap-anywhere text-ink">{render_slot(@inner_block)}</dd>
    </div>
    """
  end

  defp chats?(agent), do: agent.kind == :chat and not agent.archived?

  defp about(%{kind: kind, project: project}) do
    kind =
      case kind do
        :chat -> "Chat agent"
        :worker_template -> "Worker template"
        :system -> "System agent"
      end

    case project do
      %{name: name, domain: domain} when domain != nil ->
        "#{kind} for #{name}, a #{domain} project."

      %{name: name} ->
        "#{kind} for #{name}."

      nil ->
        "#{kind} with no project."
    end
  end

  defp error(:not_found, instance, slug),
    do: "#{instance} has no agent #{slug} that this machine may see."

  defp error(why, instance, _slug), do: LinkedAgents.why(why, instance, "this agent is")
end
