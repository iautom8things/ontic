defmodule OnticWeb.ProjectLive.LinkedBoard do
  @moduledoc """
  The Board tab of a project on a linked machine (ontic.web.project.req.linked_board): the
  boards that machine has for the project, with their counts, and the ticket workbench over them
  (`OnticWeb.BwWorkbench`), as on the tab of a project here.

  `Ontic.Fleet.Tickets` reads the counts, when the tab opens and again when that machine sends
  something new. The workbench asks for the tickets then too, at most every half a minute. What
  stands there stays until the next answer.

  The Board tab of a project that this machine has too lists the open tickets of each board
  below its own (`OnticWeb.ProjectLive.BoardsThere`), with `boards/1`.
  """
  use OnticWeb, :html

  import Phoenix.LiveView, only: [start_async: 3]

  alias Ontic.Fleet.Tickets
  alias OnticWeb.ProjectLive.LinkedWork
  alias OnticWeb.TicketComponents

  @page 50

  @again_ms to_timeout(second: 30)

  def new, do: %{limit: @page, pages: nil}

  @doc "The board of the tab, which has the counts alone. `at` is when its tickets were asked for."
  def counts, do: %{limit: 0, pages: nil, at: nil}

  @doc "Has the next `read/1` ask for the tickets too, after a change that the owner made."
  def changed(socket), do: update(socket, :board, &%{&1 | at: nil})

  @doc "`board` with room for one more page."
  @spec longer(map()) :: map()
  def longer(board), do: %{board | limit: board.limit + @page}

  @doc "Reads a page of each board the project has there. `project` must be read before."
  def read(%{assigns: %{instance: name, project: %{"boards" => boards}, board: board}} = socket)
      when is_list(boards) do
    now = System.monotonic_time(:millisecond)
    at = if board.at && now - board.at < @again_ms, do: board.at, else: now

    socket
    |> assign(board: %{board | at: at})
    |> start_async(:linked_board, fn -> pages(name, boards, board.limit) end)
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
  attr :slug, :string, required: true, doc: "the project's there"
  attr :work, :map, required: true, doc: "`OnticWeb.ProjectLive.LinkedWork`"

  def tab(assigns) do
    ~H"""
    <section id="project-tickets" class="grid min-w-0 gap-4">
      <LinkedWork.board_actions work={@work} />
      <LinkedWork.silent work={@work} />
      <.asking :if={@board.pages == nil} instance={@instance} />
      <.none :if={@board.pages == []} id="linked-board-empty" instance={@instance} />
      <ul
        :if={@board.pages not in [nil, []]}
        id="linked-boards"
        class="divide-y divide-line border-y border-line"
      >
        <li
          :for={there <- @board.pages}
          id={"linked-board-" <> there.slug}
          class="flex flex-wrap items-center gap-x-3 gap-y-1 py-2"
        >
          <span class="inline-flex min-w-0 items-center gap-2 font-medium text-ink">
            <OnticWeb.Glyphs.kind_glyph kind={:ticket} class="size-4" />
            <span class="wrap-anywhere">{there.name}</span>
            <.domain_tag :if={there.domain} domain={there.domain} />
          </span>
          <span :if={there.found} class="text-meta text-graphite tabular-nums">
            {there.found.total} open, {there.found.closed} closed
          </span>
          <span class="ml-auto flex flex-wrap items-center gap-1">
            <.new_ticket there={there} />
            <LinkedWork.board_buttons work={@work} board={there.there} />
          </span>
        </li>
      </ul>
      <.live_component
        :if={@board.pages not in [nil, []]}
        module={OnticWeb.BwWorkbench}
        id="project-bw-workbench"
        mode={:project}
        boards={[]}
        there={%{machine: @instance, slug: @slug, at: @board.at}}
        refs={[]}
        tick={0}
      />
    </section>
    """
  end

  attr :instance, :string, required: true

  defp asking(assigns) do
    ~H"""
    <p class="flex items-center gap-2 text-body-sm text-graphite">
      <.spinner size="sm" /> Asking {@instance} for the tickets.
    </p>
    """
  end

  attr :id, :string, required: true
  attr :instance, :string, required: true

  defp none(assigns) do
    ~H"""
    <.empty_state id={@id} icon="hero-ticket">
      This project has no ticket board on {@instance}.
    </.empty_state>
    """
  end

  attr :there, :map, required: true

  defp new_ticket(assigns) do
    ~H"""
    <.button
      :if={@there.changes?}
      id={"linked-board-new-" <> @there.slug}
      size="sm"
      navigate={~p"/tickets/new?#{[board: @there.slug]}"}
    >
      New ticket
    </.button>
    """
  end

  attr :board, :map, required: true
  attr :instance, :string, required: true

  @doc """
  The boards of one machine, each with its open tickets, or that it is still asked, or that it
  has none. They stand beside boards of another, so each names its machine.
  """
  def boards(assigns) do
    ~H"""
    <div class="grid min-w-0 gap-6">
      <.asking :if={@board.pages == nil} instance={@instance} />
      <.none
        :if={@board.pages == []}
        id={"linked-board-empty-" <> @instance}
        instance={@instance}
      />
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
          <.instance_tag name={@instance} variant={:pill} />
          <span :if={there.found} class="text-meta text-graphite tabular-nums">
            {there.found.total} open, {there.found.closed} closed
          </span>
          <span class="ml-auto flex flex-wrap items-center gap-1">
            <.new_ticket there={there} />
            <.button
              id={"linked-board-all-" <> there.slug}
              size="sm"
              intent={:tertiary}
              navigate={"/tickets?" <> URI.encode_query(board: there.slug)}
            >
              Search and filter
            </.button>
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
