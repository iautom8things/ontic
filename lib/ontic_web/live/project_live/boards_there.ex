defmodule OnticWeb.ProjectLive.BoardsThere do
  @moduledoc """
  The boards that linked machines have for a project of this machine, below its own on the Board
  tab (ontic.web.project.req.boards_there), drawn as on the page of a project that lives only
  there (`OnticWeb.ProjectLive.LinkedBoard`).

  Each machine is asked on its own when the tab opens, and again when one sends something new, at
  most once every few seconds. What one sent before stays while it is away and goes when it
  refuses. `OnticWeb.ProjectLive` calls `load/1` from its tab load. This module
  attaches its own hooks once per page.
  """
  use OnticWeb, :html

  import Phoenix.LiveView,
    only: [attach_hook: 4, connected?: 1, put_private: 3, start_async: 3]

  import OnticWeb.Components.ScheduleComponents, only: [linked_note: 1]

  alias Ontic.Fleet.{Remote, Store}
  alias OnticWeb.LinkedAsk
  alias OnticWeb.ProjectLive.{Linked, LinkedBoard}

  @what "boards"
  @read_again_ms 3_000

  @doc "Asks each machine that has the project. What stands there stays until it answers."
  def load(%{assigns: %{project: project}} = socket) do
    before = Map.new(socket.assigns[:boards_there] || [], &{&1.name, &1})

    there =
      for {name, slug} <- Remote.places(project),
          do:
            Map.put(
              before[name] || %{name: name, board: LinkedBoard.new(), note: nil},
              :slug,
              slug
            )

    socket = socket |> hook() |> assign(boards_there: there)
    if connected?(socket), do: Enum.reduce(there, socket, &ask/2), else: socket
  end

  defp ask(%{name: name, slug: slug, board: %{limit: limit}}, socket),
    do: start_async(socket, {:boards_there, name}, fn -> read(name, slug, limit) end)

  defp read(name, slug, limit) do
    case online?(name) && Remote.open_project(name, slug) do
      false -> {:error, LinkedAsk.away(name, @what)}
      # It is only shared with this machine, as on its page there.
      {:ok, %{"shared" => true}} -> :none
      {:ok, %{"boards" => boards}} when is_list(boards) -> LinkedBoard.pages(name, boards, limit)
      {:ok, _older} -> {:error, LinkedAsk.older(name, @what)}
      {:error, :not_found} -> :none
      {:error, {:closed, words}} -> {:closed, name <> ": " <> words}
      {:error, {:refused, words}} -> {:error, name <> ": " <> words}
      {:error, :timeout} -> {:error, LinkedAsk.unread(name, :late, @what)}
      {:error, _offline} -> {:error, LinkedAsk.away(name, @what)}
    end
  end

  defp online?(name), do: match?(%{enabled: true, status: :online}, Store.get(name))

  defp hook(socket) do
    if socket.private[:boards_there_hooked] do
      socket
    else
      socket
      |> put_private(:boards_there_hooked, true)
      |> attach_hook(:boards_there, :handle_event, &handle_event/3)
      |> attach_hook(:boards_there, :handle_info, &handle_info/2)
      |> attach_hook(:boards_there, :handle_async, &handle_async/3)
    end
  end

  @doc false
  def handle_event("more_linked_tickets", %{"machine" => name}, socket) do
    socket = change(socket, name, &%{&1 | board: LinkedBoard.longer(&1.board)})
    there = Enum.find(socket.assigns.boards_there, &(&1.name == name))
    {:halt, if(there, do: ask(there, socket), else: socket)}
  end

  def handle_event(_event, _params, socket), do: {:cont, socket}

  @doc false
  def handle_info(:fleet_refreshed, %{assigns: %{tab: "tickets"}} = socket) do
    if socket.private[:boards_there_soon] do
      {:cont, socket}
    else
      Process.send_after(self(), :read_boards_there, @read_again_ms)
      {:cont, put_private(socket, :boards_there_soon, true)}
    end
  end

  def handle_info(:read_boards_there, socket) do
    socket = put_private(socket, :boards_there_soon, false)
    {:halt, if(socket.assigns[:tab] == "tickets", do: load(socket), else: socket)}
  end

  def handle_info(_message, socket), do: {:cont, socket}

  @doc false
  def handle_async({:boards_there, name}, {:ok, answer}, socket) do
    {:halt,
     change(socket, name, fn there ->
       case answer do
         :none -> %{there | board: %{there.board | pages: :none}, note: nil}
         {:closed, words} -> %{there | board: %{there.board | pages: nil}, note: words}
         {:error, words} -> %{there | note: words}
         pages -> %{there | board: LinkedBoard.put(known(there.board), pages), note: nil}
       end
     end)}
  end

  def handle_async({:boards_there, name}, {:exit, _reason}, socket),
    do: {:halt, change(socket, name, &%{&1 | note: LinkedAsk.unread(name, :late, @what)})}

  def handle_async(_name, _answer, socket), do: {:cont, socket}

  defp known(%{pages: :none} = board), do: %{board | pages: nil}
  defp known(board), do: board

  defp change(socket, name, change) do
    update(socket, :boards_there, fn all ->
      for there <- all, do: if(there.name == name, do: change.(there), else: there)
    end)
  end

  ## Rendering

  attr :there, :list, required: true, doc: "the machines, as `load/1` has them"

  @doc "Above this machine's boards: that others follow below them."
  def line(assigns) do
    assigns = assign(assigns, names: for(there <- shown(assigns.there), do: there.name))

    ~H"""
    <p :if={@names != []} id="boards-there-line" class="mb-3 text-meta text-graphite">
      The boards on {OnticWeb.ShellComponents.names(@names)} are <a
        href="#boards-there"
        class="underline"
      >below</a>.
    </p>
    """
  end

  attr :there, :list, required: true

  def tab(assigns) do
    assigns = assign(assigns, shown: shown(assigns.there))

    ~H"""
    <section :if={@shown != []} id="boards-there" class="mt-8 grid min-w-0 scroll-mt-16 gap-6">
      <div :for={there <- @shown} id={"boards-there-" <> there.name} class="min-w-0">
        <.linked_note
          :if={there.note}
          id={"boards-there-note-" <> there.name}
          name={there.name}
          text={there.note}
        />
        <p :if={path = Linked.board_path(there.name, there.slug)} class="mb-3">
          <.link
            id={"boards-there-open-" <> there.name}
            navigate={path}
            class="inline-flex min-h-(--o-hit) items-center gap-1 text-body-sm font-semibold text-ink hover:underline"
          >
            Open the board on {there.name}
            <.icon name="hero-chevron-right-mini" class="size-4 shrink-0 text-icon" />
          </.link>
        </p>
        <LinkedBoard.boards
          :if={there.board.pages != nil or there.note == nil}
          board={there.board}
          instance={there.name}
          tag
        />
      </div>
    </section>
    """
  end

  defp shown(there), do: Enum.reject(there, &(&1.board.pages == :none))
end
