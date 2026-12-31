defmodule OnticWeb.ProjectLive.LinkedBoard do
  @moduledoc """
  The Board tab of a project on a linked machine (ontic.web.project.req.linked_board): the
  open tickets of the boards that machine has for the project. Each leads to the ticket's page
  here, and a board to its tickets on /tickets, which has the filters.

  `Ontic.Fleet.Tickets` reads them, when the tab opens and again when that machine sends
  something new. What stands there stays until the next answer.

  The Board tab of a project that this machine has too draws the same boards below its own
  (`OnticWeb.ProjectLive.BoardsThere`).
  """
  use OnticWeb, :html

  import Phoenix.LiveView, only: [start_async: 3]

  alias Ontic.Fleet.Tickets
  alias OnticWeb.ProjectLive.LinkedWork
  alias OnticWeb.TicketComponents

  @page 50

  def new, do: %{limit: @page, pages: nil}

  def more(socket), do: socket |> update(:board, &longer/1) |> read()

  @doc "`board` with room for one more page."
  @spec longer(map()) :: map()
  def longer(board), do: %{board | limit: board.limit + @page}

  @doc "Reads a page of each board the project has there. `project` must be read before."
  def read(%{assigns: %{instance: name, project: %{"boards" => boards}, board: board}} = socket)
      when is_list(boards) do
    start_async(socket, :linked_board, fn -> pages(name, boards, board.limit) end)
  end

  def read(socket), do: socket

  @doc "A page of each of the `boards` that the machine `name` has for a project."
  @spec pages(String.t(), [map()], pos_integer()) :: [map()]
  def pages(name, boards, limit) do
    machine = Enum.find(Tickets.machines(), &(&1.name == name))

    for %{"slug" => slug, "name" => title, "domain" => domain} <- boards,
        domain = domain(domain),
        do: %{
          slug: Tickets.slug(name, slug),
          there: slug,
          changes?: machine != nil and machine.changes?,
          name: title,
          domain: domain,
          page: page(machine, name, domain, %{"board" => slug, "limit" => limit})
        }
  end

  defp page(nil, name, _domain, _params), do: {:error, Tickets.words(name, :offline)}
  defp page(machine, _name, domain, params), do: Tickets.list(machine, domain, params)

  def answered(%{assigns: %{board: board}} = socket, {:ok, pages}),
    do: assign(socket, board: put(board, pages))

  def answered(socket, {:exit, _reason}), do: socket

  @doc "`board` with the `pages` that came. One that failed keeps the tickets it had, one refused does not."
  @spec put(map(), [map()]) :: map()
  def put(board, pages) do
    before = Map.new(board.pages || [], &{&1.slug, &1})

    pages =
      for %{slug: slug, page: page} = there <- pages do
        case page do
          {:ok, found} -> Map.merge(there, %{found: found, failed: nil})
          {:refused, why} -> Map.merge(there, %{found: nil, failed: why})
          {:error, why} -> Map.merge(there, %{found: before[slug][:found], failed: why})
        end
      end

    %{board | pages: pages}
  end

  defp domain("work"), do: :work
  defp domain("personal"), do: :personal
  defp domain(_unknown), do: nil

  attr :board, :map, required: true
  attr :instance, :string, required: true
  attr :work, :map, required: true, doc: "`OnticWeb.ProjectLive.LinkedWork`"

  def tab(assigns) do
    ~H"""
    <section id="project-tickets" class="grid min-w-0 gap-6">
      <LinkedWork.board_actions work={@work} />
      <LinkedWork.silent work={@work} />
      <.boards board={@board} instance={@instance} work={@work} />
    </section>
    """
  end

  attr :board, :map, required: true
  attr :instance, :string, required: true

  attr :work, :map, default: nil, doc: "with it each board has Sync and Unlink"

  attr :tag, :boolean,
    default: false,
    doc: "each board names its machine, beside boards of another"

  @doc "The boards of one machine, or that it is still asked, or that it has none."
  def boards(assigns) do
    ~H"""
    <div class="grid min-w-0 gap-6">
      <p :if={@board.pages == nil} class="flex items-center gap-2 text-body-sm text-graphite">
        <.spinner size="sm" /> Asking {@instance} for the tickets.
      </p>
      <.empty_state
        :if={@board.pages == []}
        id={if @tag, do: "linked-board-empty-" <> @instance, else: "linked-board-empty"}
        icon="hero-ticket"
      >
        This project has no ticket board on {@instance}.
      </.empty_state>
      <section
        :for={there <- @board.pages || []}
        id={"linked-board-" <> there.slug}
        class="grid min-w-0 gap-2"
      >
        <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
          <h2 class="inline-flex min-w-0 items-center gap-2 text-body font-semibold text-ink">
            <OnticWeb.Glyphs.kind_glyph kind={:ticket} class="size-4" />
            <span class="wrap-anywhere">{there.name}</span>
          </h2>
          <.instance_tag :if={@tag} name={@instance} variant={:pill} />
          <span :if={there.found} class="text-meta text-graphite tabular-nums">
            {there.found.total} open, {there.found.closed} closed
          </span>
          <span class="ml-auto flex flex-wrap items-center gap-1">
            <.button
              :if={there.changes?}
              id={"linked-board-new-" <> there.slug}
              size="sm"
              navigate={~p"/tickets/new?#{[board: there.slug]}"}
            >
              New ticket
            </.button>
            <.button
              id={"linked-board-all-" <> there.slug}
              size="sm"
              intent={:tertiary}
              navigate={"/tickets?" <> URI.encode_query(board: there.slug)}
            >
              Search and filter
            </.button>
            <LinkedWork.board_buttons :if={@work} work={@work} board={there.there} />
          </span>
        </div>
        <p :if={there.failed} id={"linked-board-failed-" <> there.slug} class="text-body-sm text-ink">
          {there.failed}
        </p>
        <.empty_state
          :if={there.found && there.found.rows == []}
          id={"linked-board-none-" <> there.slug}
          icon="hero-ticket"
        >
          No open tickets.
        </.empty_state>
        <ul
          :if={there.found && there.found.rows != []}
          class="divide-y divide-line border-y border-line"
        >
          <TicketComponents.ticket_row
            :for={row <- there.found.rows}
            id={"linked-" <> key(there, row)}
            card={card(there, row)}
          />
        </ul>
        <.button
          :if={there.found && there.found.total > length(there.found.rows)}
          id={"linked-board-more-" <> there.slug}
          phx-click="more_linked_tickets"
          phx-value-machine={@instance}
          class="justify-self-start"
        >
          Show more
        </.button>
      </section>
    </div>
    """
  end

  defp key(there, row), do: TicketComponents.ticket_key(there.slug, row.ticket["id"])

  defp card(there, %{ticket: ticket, blockers: blockers} = row) do
    %{
      key: key(there, row),
      ticket: ticket,
      board: there |> Map.take([:slug, :name, :domain]) |> Map.put(:lead, row.board[:lead]),
      blockers: blockers,
      current?: false,
      show_board: false,
      click: JS.navigate("/tickets/#{there.slug}/#{ticket["id"]}")
    }
  end
end
