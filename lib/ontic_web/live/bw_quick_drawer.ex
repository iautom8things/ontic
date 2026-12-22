defmodule OnticWeb.BwQuickDrawer do
  @moduledoc """
  The quick tickets drawer, Cmd+B on a Mac and Ctrl+B elsewhere, from any
  page (ontic.web.shell.req.bw_quick_drawer). It mounts once inside
  `#shell-keys` and, closed, draws one empty element and reads nothing.

  `OnticWeb.Live.Shell` opens it with the page's project, when it has one,
  and the ticket ids visible on screen. It scopes to that project's boards
  with a one-tap switch to every board, and lands on On this screen when
  any visible id is a real ticket. The scope is a two-way switch, the
  project or All boards. It wraps `OnticWeb.BwWorkbench` in `:drawer`
  mode.

  Escape and an outside tap run `bwq-escape`: an open ticket goes back to
  the list first, then the drawer closes. The close button closes it at
  once. Either way it tells the page (`:bwq_closed`) so the shell stops
  following tickets.
  """
  use OnticWeb, :live_component

  alias Ontic.Bw.Store
  alias Ontic.Projects.{BoardLinks, Project}

  @doc """
  The project a page is about, read from what its assigns already hold: a
  project page's project, a project thread's project, or an agent's
  project. Any other page, or a project not saved yet, gives nil, and the
  drawer shows every board.
  """
  @spec project_for(map()) :: Project.t() | nil
  def project_for(%{project: %Project{id: id} = project}) when is_binary(id), do: project
  def project_for(%{thread: %{project: %Project{} = project}}), do: project

  def project_for(%{agent: %{project_id: id}}) when is_binary(id),
    do: Ontic.Projects.get(id, as: :owner)

  def project_for(_assigns), do: nil

  @impl Phoenix.LiveComponent
  def mount(socket),
    do:
      {:ok,
       assign(socket, open?: false, project: nil, all?: false, refs: [], boards: [], tick: 0)}

  @impl Phoenix.LiveComponent
  def update(%{open: %{} = open}, socket) do
    project = open[:project]

    {:ok,
     socket
     |> assign(open?: true, project: project, all?: is_nil(project), refs: open[:refs] || [])
     |> reload()}
  end

  def update(%{close: true}, socket), do: {:ok, close(socket)}

  def update(%{refresh: true}, %{assigns: %{open?: true}} = socket), do: {:ok, reload(socket)}

  def update(%{refresh: true}, socket), do: {:ok, socket}
  def update(assigns, socket), do: {:ok, assign(socket, id: assigns.id)}

  @impl Phoenix.LiveComponent
  def handle_event("bwq-escape", _params, socket) do
    send_update(OnticWeb.BwWorkbench, id: "bwq-workbench", escape: true)
    {:noreply, socket}
  end

  def handle_event("bwq-close", _params, socket), do: {:noreply, close(socket)}

  def handle_event("bwq-scope", _params, %{assigns: %{project: nil}} = socket),
    do: {:noreply, socket}

  def handle_event("bwq-scope", %{"scope" => scope}, socket),
    do: {:noreply, socket |> assign(all?: scope == "all") |> reload()}

  defp reload(%{assigns: assigns} = socket) do
    boards = if assigns.all?, do: Store.boards(), else: BoardLinks.for_project(assigns.project)
    assign(socket, boards: boards, tick: assigns.tick + 1)
  end

  defp close(%{assigns: %{open?: false}} = socket), do: socket

  defp close(socket) do
    send(self(), :bwq_closed)
    assign(socket, open?: false, refs: [], boards: [])
  end

  @impl Phoenix.LiveComponent
  def render(%{open?: false} = assigns) do
    ~H"""
    <div id={@id}></div>
    """
  end

  def render(assigns) do
    ~H"""
    <div id={@id}>
      <.sheet
        id="bw-quick-drawer"
        desk={:drawer}
        detents={[:medium, :large]}
        data-keys-dialog
        close={JS.push("bwq-escape", target: @myself)}
        focus="#bwq-filters-q"
        pad={false}
        role="dialog"
        aria-modal="true"
        aria-labelledby="bw-quick-title"
        class="desk:w-(--o-layout-dialog)! desk:max-w-full"
      >
        <div class="flex shrink-0 flex-wrap items-center gap-x-3 gap-y-1 border-b border-line px-4 pb-3 pt-2 desk:pt-4">
          <h2 id="bw-quick-title" class="min-w-0 flex-1 text-body font-semibold text-ink">
            Tickets
          </h2>
          <.segmented
            :if={@project}
            id="bwq-scope"
            label="Boards shown"
            name="scope"
            size="sm"
            value={if(@all?, do: "all", else: "project")}
            options={[%{value: "project", label: @project.name}, %{value: "all", label: "All boards"}]}
            on_pick="bwq-scope"
            phx-target={@myself}
          />
          <.icon_button
            id="bwq-close"
            icon="hero-x-mark"
            label="Close tickets"
            phx-click="bwq-close"
            phx-target={@myself}
          />
        </div>
        <div class="min-h-0 flex-1 overflow-y-auto px-4 pt-3 pb-safe-sheet">
          <.live_component
            module={OnticWeb.BwWorkbench}
            id="bwq-workbench"
            mode={:drawer}
            boards={@boards}
            refs={@refs}
            tick={@tick}
          />
        </div>
      </.sheet>
    </div>
    """
  end
end
