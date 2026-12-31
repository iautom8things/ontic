defmodule OnticWeb.ProjectLive.LinkedBoard do
  @moduledoc """
  The Board tab of a project on a linked machine (ontic.web.project.req.linked_board): the
  open tickets of the boards that machine has for the project. Each leads to the ticket's page
  here, and a board to its tickets on /tickets, which has the filters.

  `Ontic.Fleet.Tickets` reads them, when the tab opens and again when that machine sends
  something new. What stands there stays until the next answer.
  """
  use OnticWeb, :html

  import Phoenix.LiveView, only: [start_async: 3]

  alias Ontic.Fleet.Tickets
  alias OnticWeb.ProjectLive.LinkedWork
  alias OnticWeb.TicketComponents

  @page 50

  def new, do: %{limit: @page, pages: nil}

  def more(socket),
    do: socket |> update(:board, &%{&1 | limit: &1.limit + @page}) |> read()

  @doc "Reads a page of each board the project has there. `project` must be read before."
  def read(%{assigns: %{instance: name, project: %{"boards" => boards}, board: board}} = socket)
      when is_list(boards) do
    start_async(socket, :linked_board, fn ->
      machine = Enum.find(Tickets.machines(), &(&1.name == name))

      for %{"slug" => slug, "name" => title, "domain" => domain} <- boards,
          domain = domain(domain),
          do: %{
            slug: Tickets.slug(name, slug),
            there: slug,
            changes?: machine != nil and machine.changes?,
            name: title,
            domain: domain,
            page: page(machine, name, domain, %{"board" => slug, "limit" => board.limit})
          }
    end)
  end

  def read(socket), do: socket

  defp page(nil, name, _domain, _params), do: {:error, Tickets.words(name, :offline)}
  defp page(machine, _name, domain, params), do: Tickets.list(machine, domain, params)

  def answered(%{assigns: %{board: board}} = socket, {:ok, pages}) do
    before = Map.new(board.pages || [], &{&1.slug, &1})

    pages =
      for %{slug: slug, page: page} = there <- pages do
        case page do
          {:ok, found} -> Map.merge(there, %{found: found, failed: nil})
          {:error, why} -> Map.merge(there, %{found: before[slug][:found], failed: why})
        end
      end

    assign(socket, board: %{board | pages: pages})
  end

  def answered(socket, {:exit, _reason}), do: socket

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
      <p :if={@board.pages == nil} class="flex items-center gap-2 text-body-sm text-graphite">
        <.spinner size="sm" /> Asking {@instance} for the tickets.
      </p>
      <.empty_state :if={@board.pages == []} id="linked-board-empty" icon="hero-ticket">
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
            <LinkedWork.board_buttons work={@work} board={there.there} />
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
          class="justify-self-start"
        >
          Show more
        </.button>
      </section>
    </section>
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
