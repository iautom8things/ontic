defmodule OnticWeb.ProjectTabLive do
  @moduledoc """
  One tab of a project of this machine as a page of its own, for the frame of a linked machine
  (ontic.decision.peer_ui_embed). It has what belongs to that tab and nothing else of the project's
  page. The page around the frame draws the name and the other tabs.

  Only `OnticWeb.PageRouter` has it. Here the tab stands on `OnticWeb.ProjectLive`.
  """
  use OnticWeb, :live_view

  alias Ontic.{Instances, Projects}
  alias OnticWeb.ProjectLive.{StarterBoard, Tickets}

  @refresh_ms 150

  @impl Phoenix.LiveView
  def mount(%{"slug" => slug}, _session, socket) do
    project = Projects.get_by_slug(slug, as: :owner)

    if connected?(socket) and project do
      Phoenix.PubSub.subscribe(Ontic.PubSub, "project:#{project.id}")
      Phoenix.PubSub.subscribe(Ontic.PubSub, "bw:tickets")
    end

    socket =
      assign(socket, slug: slug, project: project, tab: "tickets", starter: nil, refresh: nil)

    {:ok, if(project, do: Tickets.load(socket), else: socket)}
  end

  @impl Phoenix.LiveView
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_event(event, params, socket), do: StarterBoard.handle_event(event, params, socket)

  @impl Phoenix.LiveView
  def handle_async(request, result, socket),
    do: StarterBoard.handle_async(request, result, socket)

  @impl Phoenix.LiveView
  def handle_info({:ledger_changed, %{tables: tables}}, %{assigns: %{project: %{}}} = socket) do
    if Enum.any?(tables, &(&1 in ~w(projects project_boards))) do
      project = Projects.get(socket.assigns.project.id, as: :owner) || socket.assigns.project
      {:noreply, socket |> assign(project: project) |> Tickets.load()}
    else
      {:noreply, socket}
    end
  end

  # Ticket changes come in bursts, so the first waits for the rest.
  def handle_info(message, %{assigns: %{refresh: nil}} = socket)
      when elem(message, 0) in [:bw_tickets_changed, :bw_board_state],
      do: {:noreply, assign(socket, refresh: Process.send_after(self(), :refresh, @refresh_ms))}

  def handle_info(:refresh, socket),
    do: {:noreply, socket |> assign(refresh: nil) |> Tickets.refresh()}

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
      <OnticWeb.ShellComponents.page width={:work}>
        <.empty_state :if={!@project} id="project-tab-gone" icon="hero-folder">
          {Instances.name()} has no project with the short name {@slug}.
          <:action>
            <.button id="project-tab-back" navigate={~p"/projects"}>Open the projects</.button>
          </:action>
        </.empty_state>
        <div :if={@project && StarterBoard.shown?(@project, @bwt, @starter)} class="mb-6">
          <StarterBoard.board starter={@starter} />
        </div>
        <Tickets.tab :if={@project} bwt={@bwt} project={@project} />
      </OnticWeb.ShellComponents.page>
    </Layouts.app>
    """
  end
end
