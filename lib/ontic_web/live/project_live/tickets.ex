defmodule OnticWeb.ProjectLive.Tickets do
  @moduledoc """
  The project's Board tab, `?tab=tickets` (ontic.web.project.req.board_tab):
  the project's bw boards (`Ontic.Projects.BoardLinks.for_project/1`), each
  with its counts, Sync, and Unlink when the owner linked it by hand; Link
  board, a menu of the other listed boards that names the domain rule for
  the ones a work project cannot take; Add board for a board the repo
  catalog found in the project's folder or repo that the list lacks; and
  the ticket workbench (`OnticWeb.BwWorkbench`) over those boards.

  `OnticWeb.ProjectLive` calls `load/1` from its tab load and `refresh/1`
  when tickets change. This module attaches its own hooks once per page:
  "bwt-" events and the Sync read, which runs in `start_async/3`. Add
  board picks by index from the server's own list, never a path the
  browser sends.
  """
  use OnticWeb, :html

  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3, start_async: 3]

  alias Ontic.{Bw, Repos}
  alias Ontic.Bw.{Boards, Workbench}
  alias Ontic.Projects.BoardLinks
  alias Ontic.Repos.Domain

  @doc "Reads the tab's boards and counts. Hooks attach on the first call."
  def load(%{assigns: %{project: project}} = socket) do
    socket = hook(socket)
    previous = socket.assigns[:bwt] || %{tick: 0, refused: nil, sync: nil}
    boards = BoardLinks.for_project(project)

    assign(
      socket,
      :bwt,
      Map.merge(previous, %{
        tick: previous.tick + 1,
        boards: boards,
        setup_incomplete?:
          Ontic.Instances.starter?() and is_binary(project.repo_key) and
            not Repos.Starter.confirmed?(project),
        summary: Workbench.summary(Workbench.snapshot(boards)),
        unlisted: BoardLinks.unlisted_for_project(project),
        available: BoardLinks.available_to_link(project, boards)
      })
    )
  end

  @doc """
  Reads each board's load state, labels and counts again and has the
  workbench read its tickets again.
  """
  def refresh(%{assigns: %{bwt: %{boards: boards} = bwt}} = socket) do
    boards = BoardLinks.with_state(boards)

    assign(socket, :bwt, %{
      bwt
      | tick: bwt.tick + 1,
        boards: boards,
        summary: Workbench.summary(Workbench.snapshot(boards))
    })
  end

  def refresh(socket), do: socket

  defp hook(socket) do
    if socket.private[:bwt_hooked] do
      socket
    else
      socket
      |> Phoenix.LiveView.put_private(:bwt_hooked, true)
      |> attach_hook(:bw_tickets_tab, :handle_event, &handle_event/3)
      |> attach_hook(:bw_tickets_tab, :handle_async, &handle_async/3)
    end
  end

  ## Hooks

  @doc false
  def handle_event("bwt-link-board", %{"board" => slug}, socket) do
    project = socket.assigns.project

    case Enum.find(socket.assigns.bwt.available, &(&1.board.slug == slug)) do
      %{allowed?: true, board: board} ->
        case BoardLinks.link(project, board.path, by: :owner) do
          {:ok, _link} ->
            {:halt,
             socket |> put_refused(nil) |> load() |> put_flash(:info, "Linked #{board.name}.")}

          {:error, {:refused, _rule}} ->
            {:halt, put_refused(socket, refused_text(board))}

          {:error, _reason} ->
            {:halt,
             socket |> load() |> put_flash(:error, "Could not link #{board.name}. Try again.")}
        end

      %{allowed?: false, board: board} ->
        {:halt, put_refused(socket, refused_text(board))}

      nil ->
        {:halt, load(socket)}
    end
  end

  def handle_event("bwt-unlink-board", %{"board" => slug}, socket) do
    case Enum.find(socket.assigns.bwt.boards, &(&1.slug == slug and &1.explicit?)) do
      nil ->
        {:halt, load(socket)}

      board ->
        BoardLinks.unlink(socket.assigns.project, board.path, by: :owner)
        {:halt, socket |> load() |> put_flash(:info, "Unlinked #{board.name}.")}
    end
  end

  def handle_event("bwt-add-board", %{"index" => index}, socket) do
    with {i, ""} <- Integer.parse(to_string(index)),
         %{path: path, name: name} <- Enum.at(socket.assigns.bwt.unlisted, i),
         %{has_bw_board?: true} = entry <- Repos.by_path(path) || :no_board,
         {domain, _source} = Domain.classify(path, entry[:remote_owner], Boards.entries()),
         {:ok, _board} <- Bw.add_board_path(:owner, path, domain, watch_on_home: false) do
      {:halt,
       socket
       |> load()
       |> put_flash(:info, "Added #{name}. Its tickets stay off Home until you watch it.")}
    else
      _refused ->
        {:halt,
         socket
         |> load()
         |> put_flash(
           :error,
           "That board is no longer in this project's folder, so nothing was added."
         )}
    end
  end

  def handle_event("bwt-sync-board", %{"board" => slug}, socket) do
    case Enum.find(socket.assigns.bwt.boards, &(&1.slug == slug)) do
      nil ->
        {:halt, socket}

      board ->
        {:halt,
         socket
         |> update_bwt(sync: %{slug: slug, name: board.name, state: :running})
         |> start_async(:bwt_sync, fn -> Bw.sync(:owner, board.path, links: false) end)}
    end
  end

  def handle_event(_event, _params, socket), do: {:cont, socket}

  @doc false
  def handle_async(:bwt_sync, {:ok, {:ok, _result}}, socket) do
    name = socket.assigns.bwt.sync && socket.assigns.bwt.sync.name
    {:halt, socket |> update_bwt(sync: nil) |> refresh() |> put_flash(:info, "Synced #{name}.")}
  end

  def handle_async(:bwt_sync, _failed, socket),
    do: {:halt, update_bwt(socket, sync: %{socket.assigns.bwt.sync | state: :failed})}

  def handle_async(_key, _result, socket), do: {:cont, socket}

  defp update_bwt(socket, changes),
    do: assign(socket, :bwt, Map.merge(socket.assigns.bwt, Map.new(changes)))

  defp put_refused(socket, text), do: update_bwt(socket, refused: text)

  defp refused_text(board),
    do: "#{board.name} is a personal board. #{work_only()}"

  defp work_only, do: "Work projects only link work boards."

  ## Rendering

  attr :bwt, :map, required: true
  attr :project, :map, required: true

  @doc "The tab's content."
  def tab(assigns) do
    assigns =
      assign(assigns,
        allowed: Enum.filter(assigns.bwt.available, & &1.allowed?),
        refused: Enum.reject(assigns.bwt.available, & &1.allowed?)
      )

    ~H"""
    <section id="project-tickets" class="grid min-w-0 gap-4">
      <div class="flex flex-wrap items-center gap-2">
        <h2 class="mr-auto text-body font-semibold text-ink">Boards</h2>
        <.menu :if={@bwt.available != []} id="bwt-link" label="Link a board">
          <:trigger
            label="Link board"
            chevron="hero-chevron-down-micro"
            class="inline-flex min-h-(--o-control-sm) items-center gap-1.5 rounded-md border border-edge px-3 text-meta font-semibold text-ink transition-colors duration-(--o-dur-fast) hover:bg-hover aria-expanded:bg-hover max-desk:min-h-(--o-hit)"
          >
            <.icon name="hero-link-mini" class="size-4" /> Link board
          </:trigger>
          <:item
            :for={%{board: board} <- @allowed}
            id={"bwt-link-" <> board.slug}
            on_pick={JS.push("bwt-link-board", value: %{board: board.slug})}
          >
            <OnticWeb.Glyphs.kind_glyph kind={:ticket} class="size-4 shrink-0" />
            <span class="min-w-0 wrap-anywhere">{board.name}</span>
            <.domain_tag domain={board.domain} />
          </:item>
          <:note :if={@refused != []}>
            {work_only()} This list leaves out {Enum.map_join(@refused, ", ", & &1.board.name)}.
          </:note>
        </.menu>
        <.button
          :for={{board, index} <- Enum.with_index(@bwt.unlisted)}
          id={"bwt-add-" <> Integer.to_string(index)}
          size="sm"
          phx-click="bwt-add-board"
          phx-value-index={index}
        >
          <.icon name="hero-plus-mini" class="size-4" /> Add {board.name}
        </.button>
      </div>
      <.refusal :if={@bwt.refused} id="bwt-refused">{@bwt.refused}</.refusal>
      <.failure
        :if={match?(%{state: :failed}, @bwt.sync)}
        id="bwt-sync-failed"
        failure={
          %{what: "Sync #{@bwt.sync.name}", error: "Could not sync the board.", modules: ["Ontic.Bw"]}
        }
      >
        Could not sync {@bwt.sync.name}.
        <:retry>
          <.button size="sm" phx-click="bwt-sync-board" phx-value-board={@bwt.sync.slug}>
            Retry
          </.button>
        </:retry>
      </.failure>
      <ul
        :if={@bwt.boards != []}
        id="bwt-boards"
        class="divide-y divide-line border-y border-line"
      >
        <li
          :for={board <- @bwt.boards}
          id={"bwt-board-" <> board.slug}
          class="flex flex-wrap items-center gap-x-3 gap-y-1 py-2"
        >
          <span class="inline-flex min-w-0 items-center gap-2 font-medium text-ink">
            <OnticWeb.Glyphs.kind_glyph kind={:ticket} class="size-4" />
            <span class="wrap-anywhere">{board.name}</span>
            <.domain_tag :if={board[:domain]} domain={board.domain} />
          </span>
          <span id={"bwt-counts-" <> board.slug} class="text-meta text-graphite">
            {counts_text(@bwt.summary.by_board[board.slug])}
          </span>
          <span class="ml-auto flex items-center gap-1">
            <.button
              id={"bwt-create-" <> board.slug}
              size="sm"
              intent={:secondary}
              navigate={~p"/tickets/new?board=#{board.slug}"}
            >
              New ticket
            </.button>
            <.button
              id={"bwt-sync-" <> board.slug}
              size="sm"
              intent={:tertiary}
              phx-click="bwt-sync-board"
              phx-value-board={board.slug}
              disabled={match?(%{state: :running}, @bwt.sync)}
            >
              {if(syncing?(@bwt.sync, board), do: "Syncing", else: "Sync")}
            </.button>
            <.button
              :if={board.explicit?}
              id={"bwt-unlink-" <> board.slug}
              size="sm"
              intent={:tertiary}
              phx-click="bwt-unlink-board"
              phx-value-board={board.slug}
            >
              Unlink
            </.button>
          </span>
        </li>
      </ul>
      <.live_component
        module={OnticWeb.BwWorkbench}
        id="project-bw-workbench"
        mode={:project}
        boards={@bwt.boards}
        refs={[]}
        tick={@bwt.tick}
      />
    </section>
    """
  end

  defp syncing?(%{state: :running, slug: slug}, %{slug: slug}), do: true
  defp syncing?(_sync, _board), do: false

  @doc "A board's counts as the owner reads them: \"2 in progress, 3 ready, 1 blocked\"."
  def counts_text(nil), do: ""

  def counts_text(%{in_progress: in_progress, ready: ready, blocked: blocked}),
    do: "#{in_progress} in progress, #{ready} ready, #{blocked} blocked"
end
