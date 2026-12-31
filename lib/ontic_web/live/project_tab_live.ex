defmodule OnticWeb.ProjectTabLive do
  @moduledoc """
  One tab of a project of this machine as a page of its own, for the frame of a linked machine
  (ontic.decision.peer_ui_embed): its Board or its Backfill. It has what belongs to that tab and
  nothing else of the project's page. The page around the frame draws the name and the other tabs.

  Only `OnticWeb.PageRouter` has it. Here the tabs stand on `OnticWeb.ProjectLive`.
  """
  use OnticWeb, :live_view

  alias Ontic.{Agents, Handover, Instances, Projects}
  alias Ontic.Projects.Lead
  alias OnticWeb.ProjectLive.{AskThere, Backfill, Facts, Leading, StarterBoard, Tickets}
  alias OnticWeb.ProjectLive.Handover, as: HandoverTab

  @refresh_ms 150
  # What else than the backfill's own tables stands on its tab.
  @backfill_tables ~w(projects facts nodes conflicts pending_items)

  @impl Phoenix.LiveView
  def mount(%{"slug" => slug} = params, _session, socket) do
    project = Projects.get_by_slug(slug, as: :owner)

    if connected?(socket) and project do
      Phoenix.PubSub.subscribe(Ontic.PubSub, "project:#{project.id}")

      if socket.assigns.live_action == :board,
        do: Phoenix.PubSub.subscribe(Ontic.PubSub, "bw:tickets")
    end

    socket = assign(socket, slug: slug, project: project, refresh: nil)
    {:ok, if(project, do: open(socket, socket.assigns.live_action, params), else: socket)}
  end

  defp open(socket, :board, _params),
    do: socket |> assign(tab: "tickets", starter: nil) |> Tickets.load()

  defp open(socket, :backfill, params) do
    if Handover.handover?(socket.assigns.project) do
      assign(socket, tab: "handover")
    else
      socket
      |> assign(tab: "backfill", step: params["step"])
      |> HandoverTab.mount()
      |> Backfill.mount()
      |> backfill(params["item"])
    end
  end

  defp backfill(%{assigns: %{project: project, step: step}} = socket, item) do
    lead = project.lead_agent_id && Agents.get(project.lead_agent_id)
    there = Leading.elsewhere(project, lead)

    socket =
      socket
      |> assign(
        stats: Facts.stats(project),
        lead: lead,
        lead_chat: if(!there, do: Lead.chat(project, lead)),
        led_there: there
      )
      |> Backfill.load(item)

    if step in ~w(sources digest), do: assign(socket, hs_target: "hs-" <> step), else: socket
  end

  @impl Phoenix.LiveView
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_event("bf-" <> _rest = event, params, %{assigns: %{tab: "backfill"}} = socket),
    do: Backfill.handle_event(event, params, socket)

  def handle_event("hs-" <> _rest = event, params, %{assigns: %{tab: "backfill"}} = socket),
    do: HandoverTab.handle_event(event, params, socket)

  def handle_event(event, params, %{assigns: %{tab: "tickets"}} = socket),
    do: StarterBoard.handle_event(event, params, socket)

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_async({:backfill_tab, _name} = request, result, socket),
    do: Backfill.handle_async(request, result, socket)

  def handle_async(:bw_check, {:ok, {unlisted, missing}}, socket),
    do: {:noreply, assign(socket, hs_unlisted: unlisted, hs_no_board: missing)}

  def handle_async(:bw_check, _stopped, socket), do: {:noreply, socket}

  def handle_async(request, result, socket),
    do: StarterBoard.handle_async(request, result, socket)

  @impl Phoenix.LiveView
  def handle_info({:ledger_changed, %{tables: tables}}, %{assigns: %{tab: "tickets"}} = socket) do
    if Enum.any?(tables, &(&1 in ~w(projects project_boards))),
      do: {:noreply, socket |> project() |> Tickets.load()},
      else: {:noreply, socket}
  end

  def handle_info({:ledger_changed, %{tables: tables}}, %{assigns: %{tab: "backfill"}} = socket) do
    if Enum.any?(tables, &(&1 in @backfill_tables or &1 in HandoverTab.tables())),
      do: {:noreply, soon(socket)},
      else: {:noreply, socket}
  end

  def handle_info(message, socket)
      when elem(message, 0) in [:bw_tickets_changed, :bw_board_state],
      do: {:noreply, soon(socket)}

  def handle_info(:refresh, %{assigns: %{tab: "backfill"}} = socket),
    do:
      {:noreply, socket |> assign(refresh: nil) |> project() |> backfill(socket.assigns.hs_item)}

  def handle_info(:refresh, socket),
    do: {:noreply, socket |> assign(refresh: nil) |> Tickets.refresh()}

  def handle_info({:backfill_tab, message}, %{assigns: %{tab: "backfill"}} = socket),
    do: Backfill.handle_info(message, socket)

  def handle_info({:handover, message}, %{assigns: %{tab: "backfill"}} = socket),
    do: HandoverTab.handle_info(message, socket)

  def handle_info(_message, socket), do: {:noreply, socket}

  # Changes come in bursts, so the first waits for the rest.
  defp soon(%{assigns: %{refresh: nil}} = socket),
    do: assign(socket, refresh: Process.send_after(self(), :refresh, @refresh_ms))

  defp soon(socket), do: socket

  defp project(%{assigns: %{project: project}} = socket),
    do: assign(socket, project: Projects.get(project.id, as: :owner) || project)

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
        <%= cond do %>
          <% !@project -> %>
            <.empty_state id="project-tab-gone" icon="hero-folder">
              {Instances.name()} has no project with the short name {@slug}.
              <:action>
                <.button id="project-tab-back" navigate={~p"/projects"}>Open the projects</.button>
              </:action>
            </.empty_state>
          <% @tab == "tickets" -> %>
            <div :if={StarterBoard.shown?(@project, @bwt, @starter)} class="mb-6">
              <StarterBoard.board starter={@starter} />
            </div>
            <Tickets.tab bwt={@bwt} project={@project} />
          <% @tab == "handover" -> %>
            <.empty_state id="project-tab-handover" icon="hero-arrow-down-tray">
              The backfill of {@project.name} is on its Handover tab.
              <:action>
                <.button
                  id="project-tab-handover-open"
                  navigate={~p"/projects/#{@project.slug}?tab=handover"}
                >
                  Open Handover
                </.button>
              </:action>
            </.empty_state>
          <% true -> %>
            <%!-- A PM on another machine is asked on the project's own page. --%>
            <Backfill.tab
              project={@project}
              pm={if !@led_there, do: AskThere.pm(assigns)}
              stats={@stats}
              scan={@bf_scan}
              selected={@bf_selected}
              import={@bf_import}
              importing={@bf_importing}
              archive={@bf_archive}
              estimate={@bf_estimate}
              kind={@bf_kind}
              value={@bf_value}
              source_error={@bf_source_error}
              resolving={@bf_resolving}
              list={@hs_list}
              run={@hs_run}
              failed_at={@hs_failed_at}
              unlisted={@hs_unlisted}
              no_board={@hs_no_board}
              digest={@hs_digest}
              now={@hs_now}
              target={@hs_target}
              harness={@bf_harness}
              pending={@bf_pending}
              on={Instances.name()}
            />
        <% end %>
      </OnticWeb.ShellComponents.page>
      <:toast :if={assigns[:hs_toast]}>
        <OnticWeb.HandoverComponents.hs_toast toast={@hs_toast} />
      </:toast>
    </Layouts.app>
    """
  end
end
