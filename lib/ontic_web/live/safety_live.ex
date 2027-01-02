defmodule OnticWeb.SafetyLive do
  @moduledoc """
  /settings/safety (ontic.web.shell.req.safety_page): every switch that decides what agents and
  linked machines may do on this machine, with what it means now (`Ontic.Safety`).

  How all agents run (`Ontic.Safety.AskFirst`), Terminals and the switches of
  `Ontic.Safety.Switches` change in place. What the owner allowed by name opens a list, and each
  line leads to the page where its switch is. In the frame of a linked machine the page is there to
  read, and it names no other link (ontic.decision.peer_ui_embed).
  """
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [page_head: 1, settings_page: 1, settings_section: 1]

  alias Ontic.{Instances, Safety, Terminals}
  alias Ontic.Safety.{AskFirst, Switches}
  alias OnticWeb.{InstancesComponents, Paths, SafetyWords}

  require Logger

  # Most of these switches tell no page that they moved.
  @again_ms to_timeout(second: 30)

  @grants [
    post: "Post to Slack and Jira without you",
    routines: "Start routines without you",
    domains: "Cross work and personal without you",
    programs: "Start agent programs without you"
  ]

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ontic.PubSub, Terminals.topic())
      Switches.subscribe()
      again()
    end

    {:ok, socket |> assign(framed?: Paths.framed?()) |> read()}
  end

  defp again, do: Process.send_after(self(), :again, @again_ms)

  # Without the name of the machine that shows the frame, no link is named.
  defp read(%{assigns: %{framed?: true}} = socket),
    do: assign(socket, :state, Safety.read(socket.assigns[:page_link] || ""))

  defp read(socket), do: assign(socket, :state, Safety.read())

  @impl Phoenix.LiveView
  def handle_info(:again, socket) do
    again()
    {:noreply, read(socket)}
  end

  def handle_info({:terminals_switched, _on?}, socket), do: {:noreply, read(socket)}
  def handle_info({:safety_switched, _name, _on?}, socket), do: {:noreply, read(socket)}
  def handle_info(_message, socket), do: {:noreply, socket}

  # Only this machine's own page has the switches (ontic.terminals.switch).
  @impl Phoenix.LiveView
  def handle_event(event, _params, %{assigns: %{framed?: false, state: state}} = socket) do
    case event do
      "switch-free" ->
        {free?, _words} = SafetyWords.free(state)
        switched(socket, "how all agents run", AskFirst.switch(:owner, not free?))

      "switch-ask-first" ->
        on? = not state.ask_first?
        switched(socket, "what asking agents start", Switches.switch(:owner, :ask_first, on?))

      "switch-terminals" ->
        switched(socket, "terminals", Terminals.switch(:owner, not state.terminals?))

      "switch-new-links" ->
        switched(socket, "new links", Switches.switch(:owner, :new_links, not state.new_links?))

      "switch-setup-pages" ->
        on? = not state.setup_pages?
        switched(socket, "setup pages", Switches.switch(:owner, :setup_pages, on?))

      _other ->
        {:noreply, socket}
    end
  end

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  defp switched(socket, _what, :ok), do: {:noreply, read(socket)}

  defp switched(socket, what, {:error, reason}) do
    Logger.warning("Could not switch #{what}: #{inspect(reason)}")
    {:noreply, socket |> read() |> put_flash(:error, "Could not switch #{what}. Try again.")}
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    {free?, free} = SafetyWords.free(assigns.state)
    assigns = assign(assigns, free?: free?, free: free, grants: @grants)

    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      nav_active={@nav_active}
      current_path={@current_path}
      waiting={@waiting}
    >
      <.settings_page id="safety-page" active={@nav_active} tab="safety">
        <.page_head crumbs={@crumbs} show_current_crumb={false} />
        <div class="grid min-w-0 grid-cols-1 gap-5">
          <.settings_section id="safety-now" title={SafetyWords.heading(@state)}>
            <:help>
              You have not picked a preset for {Instances.name()}. The rows show what is in effect.
            </:help>
            <div id="safety-summary" class="grid max-w-(--o-measure) min-w-0 grid-cols-1 gap-2">
              <p
                :for={{line, at} <- Enum.with_index(SafetyWords.summary(@state))}
                class={["min-w-0 text-body-sm", if(at == 0, do: "text-ink", else: "text-ink-2")]}
              >
                {line}
              </p>
            </div>
          </.settings_section>

          <.settings_section id="safety-agents" title="Agents">
            <:help>On always allows more.</:help>
            <div class="min-w-0 divide-y divide-line">
              <.switch_row
                id="safety-free"
                title="Agents run free"
                says={@free}
                on={@free?}
                event="switch-free"
                framed?={@framed?}
              />
              <.switch_row
                id="safety-ask-first"
                title="Agents that ask can start free ones"
                says={SafetyWords.ask_first(@state.ask_first?)}
                on={@state.ask_first?}
                event="switch-ask-first"
                framed?={@framed?}
              />
              <.list_row
                :for={{grant, title} <- @grants}
                id={"safety-#{grant}"}
                title={title}
                says={SafetyWords.grant(grant, @state.grants[grant])}
                value={SafetyWords.amount(@state.grants[grant])}
              >
                <:line
                  :for={thing <- @state.grants[grant]}
                  id={"safety-#{grant}-#{thing.kind}-#{thing.key}"}
                  icon={glyph(thing.kind)}
                  name={thing.name}
                  path={path(thing)}
                />
                <:none>
                  You allow it on a project's page, under Autonomy, or on an agent's page.
                </:none>
              </.list_row>
              <.list_row
                id="safety-servers"
                title="Use your own MCP servers"
                says={SafetyWords.servers(@state.servers)}
                value={SafetyWords.amount(@state.servers)}
              >
                <:line
                  :for={thing <- @state.servers}
                  id={"safety-servers-#{thing.kind}-#{thing.key}"}
                  icon={glyph(thing.kind)}
                  name={thing.name || "The default for all"}
                  says={kind(thing.kind)}
                  path={path(thing)}
                />
                <:none>
                  You allow it for all in Harnesses and MCP, for an agent on its page, and for one
                  thread, worker or helper in its Session info.
                </:none>
              </.list_row>
              <.switch_row
                id="safety-terminals"
                title="Terminals"
                label="Terminals on this machine"
                says={SafetyWords.terminals(@state.terminals?)}
                on={@state.terminals?}
                event="switch-terminals"
                framed?={@framed?}
              />
            </div>
          </.settings_section>

          <.settings_section id="safety-links" title="Linked machines">
            <:help :if={@state.links != []}>{SafetyWords.whose(@state.links)}</:help>
            <p
              :if={@state.links_error}
              id="safety-links-error"
              role="status"
              class="text-body-sm text-ink"
            >
              The list of linked machines {@state.links_error}. No linked machine gets in until it
              can be read.
            </p>
            <div class="min-w-0 divide-y divide-line">
              <.list_row
                :if={@state.links != []}
                id="safety-rights"
                title="What each link allows"
                says={SafetyWords.links(@state.links)}
                value={
                  if Enum.any?(@state.links, &(&1.rights != [])),
                    do: SafetyWords.many(length(@state.links), "link"),
                    else: SafetyWords.on(false)
                }
              >
                <:line
                  :for={link <- @state.links}
                  id={"safety-rights-#{link.name}"}
                  icon="hero-computer-desktop-mini"
                  name={link.name}
                  says={SafetyWords.rights(link)}
                  path={link_path(link, @framed?)}
                />
              </.list_row>
              <.list_row
                :if={@state.links != [] or @state.shared != [] or @state.links_error}
                id="safety-shared"
                title="Projects shared over a link"
                says={SafetyWords.shared(@state)}
                value={
                  if @state.shared == [],
                    do: "None",
                    else: SafetyWords.many(length(@state.shared), "project")
                }
              >
                <:line
                  :for={%{project: project} = shared <- @state.shared}
                  id={"safety-shared-#{project.slug}"}
                  icon={glyph(:project)}
                  name={project.name}
                  says={SafetyWords.shared_with(shared, @state)}
                  path={path(%{kind: :project, key: project.slug})}
                />
                <:none>You share a project on its own page, under Autonomy.</:none>
              </.list_row>
              <.switch_row
                id="safety-new-links"
                title="New links start with every right"
                says={SafetyWords.new_links(@state.new_links?)}
                on={@state.new_links?}
                event="switch-new-links"
                framed?={@framed?}
              />
              <.switch_row
                id="safety-setup-pages"
                title="Linked setup pages open in here"
                says={SafetyWords.setup_pages(@state.setup_pages?)}
                on={@state.setup_pages?}
                event="switch-setup-pages"
                framed?={@framed?}
              />
            </div>
          </.settings_section>
        </div>
      </.settings_page>
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :says, :string, required: true
  slot :inner_block, required: true, doc: "the switch, or whether it is on"

  defp state_row(assigns) do
    ~H"""
    <div id={@id} class="flex min-w-0 items-center gap-4 py-3">
      <.words title={@title} says={@says} />
      <div class="shrink-0 text-meta text-ink">{render_slot(@inner_block)}</div>
    </div>
    """
  end

  # A row that changes in place, and is there to read in a frame.
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :label, :string, default: nil, doc: "what the switch is called, when not the title"
  attr :says, :string, required: true
  attr :on, :boolean, required: true
  attr :event, :string, required: true
  attr :framed?, :boolean, required: true

  defp switch_row(assigns) do
    ~H"""
    <.state_row id={@id} title={@title} says={@says}>
      <%= if @framed? do %>
        {SafetyWords.on(@on)}
      <% else %>
        <.switch id={@id <> "-switch"} on={@on} label={@label || @title} phx-click={@event} />
      <% end %>
    </.state_row>
    """
  end

  # A row that opens what it counts. Each line leads to the page of its switch.
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :says, :string, required: true
  attr :value, :string, required: true

  slot :line do
    attr :id, :string, required: true
    attr :icon, :string, required: true
    attr :name, :string, required: true
    attr :says, :string
    attr :path, :string, required: true
  end

  slot :none, doc: "where the owner can allow it, while nothing is on"

  defp list_row(assigns) do
    ~H"""
    <details id={@id} phx-mounted={JS.ignore_attributes("open")} class="group/row min-w-0">
      <summary class="desk:-mx-2 desk:px-2 flex min-h-(--o-hit) min-w-0 cursor-pointer list-none items-center gap-4 rounded-md py-3 hover:bg-hover [&::-webkit-details-marker]:hidden">
        <.words title={@title} says={@says} />
        <span class="flex shrink-0 items-center gap-1 text-meta text-ink">
          <span data-value>{@value}</span>
          <.icon
            name="hero-chevron-right-mini"
            class="size-4 shrink-0 text-icon transition-transform duration-(--o-dur-fast) group-open/row:rotate-90"
          />
        </span>
      </summary>
      <p :if={@line == []} class="min-w-0 pb-3 text-meta text-pretty text-ink-2">
        {render_slot(@none)}
      </p>
      <ul :if={@line != []} class="grid min-w-0 grid-cols-1 pb-2">
        <li :for={line <- @line} class="min-w-0">
          <.link
            id={line.id}
            navigate={line.path}
            class="desk:-mx-2 desk:px-2 flex min-h-(--o-hit) min-w-0 items-center gap-3 rounded-md py-2 hover:bg-hover"
          >
            <.icon name={line.icon} class="size-5 shrink-0 text-icon" />
            <span class="grid min-w-0 flex-1 grid-cols-1">
              <span class="min-w-0 text-body-sm text-ink wrap-anywhere">{line.name}</span>
              <span :if={line[:says]} class="min-w-0 text-meta text-graphite wrap-anywhere">
                {line.says}
              </span>
            </span>
            <.icon name="hero-arrow-right-mini" class="size-4 shrink-0 text-icon" />
          </.link>
        </li>
      </ul>
    </details>
    """
  end

  attr :title, :string, required: true
  attr :says, :string, required: true

  defp words(assigns) do
    ~H"""
    <div class="grid min-w-0 flex-1 grid-cols-1 gap-0.5">
      <h3 class="min-w-0 text-body-sm font-semibold text-ink">{@title}</h3>
      <p class="min-w-0 text-meta text-pretty text-graphite wrap-anywhere">{@says}</p>
    </div>
    """
  end

  defp path(%{kind: :all}), do: ~p"/instances?tab=mcp"
  defp path(%{kind: :project, key: slug}), do: ~p"/projects/#{slug}" <> "#project-autonomy"
  defp path(%{kind: :agent, key: slug}), do: ~p"/agents/#{slug}"
  defp path(%{key: key}), do: ~p"/chat/#{key}"

  # A frame has the sheet of the link to the machine that shows it, and no other.
  defp link_path(_link, true), do: InstancesComponents.own_link_path()
  defp link_path(link, false), do: ~p"/instances?item=#{link.name}"

  defp glyph(:all), do: "hero-server-stack-mini"
  defp glyph(:project), do: "hero-folder-mini"
  defp glyph(:agent), do: "hero-cpu-chip-mini"
  defp glyph(:thread), do: "hero-chat-bubble-left-right-mini"
  defp glyph(:worker), do: "hero-wrench-mini"
  defp glyph(:helper), do: "hero-users-mini"

  defp kind(:all), do: nil
  defp kind(kind), do: kind |> Atom.to_string() |> String.capitalize()
end
