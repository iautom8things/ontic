defmodule OnticWeb.TicketComponents do
  @moduledoc false
  use OnticWeb, :html

  import OnticWeb.AskSheet, only: [ask_button: 1]
  import OnticWeb.ShellComponents, only: [lamp: 1]

  alias Ontic.Bw.Store
  alias Ontic.Repos.{Catalog, GitMeta}
  alias Ontic.Stamp
  alias OnticWeb.{AskTicket, DomainFocus, Glyphs, Markdown}

  @description_cap 12 * 1024

  def ticket_key(slug, id) do
    safe = fn text -> String.replace(text, ~r/[^A-Za-z0-9_-]/u, "_") end
    safe.(slug) <> "-" <> safe.(id)
  end

  def ticket_index_path(filters, selection \\ nil) do
    params =
      case selection do
        {slug, id} -> Map.put(filters, "ticket", slug <> ":" <> id)
        nil -> filters
      end

    ~p"/tickets?#{params}"
  end

  def ticket_title(ticket) do
    case ticket["title"] do
      title when is_binary(title) and title != "" -> title
      _ -> "Untitled ticket"
    end
  end

  @doc false
  def visible_board?(board, focus) do
    board[:state] != :missing and DomainFocus.matches?(board[:domain], focus)
  end

  @doc """
  What the boards visible under the current focus hold for each of `ids`: `%{board: slug, title: title}`,
  with `href`, the ticket's page, when `link` is set, or nil for an id no
  board holds (ontic.web.threads.req.ticket_chips).
  """
  @spec known_tickets([Markdown.ticket_key()], keyword()) :: %{
          Markdown.ticket_key() => map() | nil
        }
  def known_tickets(ids, opts \\ [])
  def known_tickets([], _opts), do: %{}

  def known_tickets(ids, opts) do
    focus = Keyword.get_lazy(opts, :focus, &DomainFocus.get/0)

    boards =
      Enum.filter(opts[:boards] || Store.boards(), &visible_board?(&1, focus))

    link? = Keyword.get(opts, :link, false)

    by_id = Enum.group_by(ids, &Markdown.ticket_id/1)

    # Resolve each id once per visible board. Only check the repository
    # when the board holds an id from a link.
    found =
      Enum.reduce(boards, %{}, fn board, found ->
        matches =
          for {id, keys} <- by_id,
              ticket = Store.get_summary(board.path, id),
              key <- keys,
              do: {key, id, ticket}

        repo = if Enum.any?(matches, &is_tuple(elem(&1, 0))), do: repo_key(board.path)

        for {key, id, ticket} <- matches,
            key == id or key == {repo, id},
            reduce: found do
          acc ->
            known = %{board: board.slug, title: ticket_title(ticket)}

            known =
              if link?, do: Map.put(known, :href, ~p"/tickets/#{board.slug}/#{id}"), else: known

            Map.put_new(acc, key, known)
        end
      end)

    Map.new(ids, &{&1, found[&1]})
  end

  # Boards can sit outside the catalog's scanned roots.
  defp repo_key(path) do
    case Catalog.by_path(path) do
      %{repo_key: key} ->
        key

      nil ->
        case GitMeta.read(path) do
          {:ok, meta} -> meta.repo_key
          _ -> nil
        end
    end
  end

  @doc """
  A ticket's description or comment as markdown, each ticket id in it as a
  chip (`OnticWeb.ThreadComponents.ticket_ref/1`): with `link` a chip goes
  to its ticket's page, without it the chip opens the thread's ticket
  drawer. A fact marker reads as its ref.
  """
  attr :id, :string, required: true
  attr :text, :string, default: nil
  attr :link, :boolean, default: true
  attr :focus, :any, default: nil

  attr :boards, :list, default: nil

  def ticket_prose(assigns) do
    parts = Markdown.parts(assigns.text)
    ids = for {:ticket_ref, ref, _code?, _i} <- parts, uniq: true, do: ref

    assigns =
      assign(assigns,
        parts: parts,
        tickets:
          known_tickets(ids,
            link: assigns.link,
            focus: assigns.focus || DomainFocus.get(),
            boards: assigns.boards
          )
      )

    ~H"""
    <.prose_part :for={part <- @parts} part={part} id={@id} tickets={@tickets} />
    """
  end

  # One component per part, so no whitespace lands between a chip and the
  # punctuation after it.
  defp prose_part(%{part: {:html, html}} = assigns) do
    assigns = assign(assigns, :html, html)
    ~H"{raw(@html)}"
  end

  defp prose_part(%{part: {:ref, ref, _i}} = assigns) do
    assigns = assign(assigns, :ref, ref)
    ~H"{@ref}"
  end

  defp prose_part(%{part: {:ticket_ref, ref, form, i}} = assigns) do
    assigns =
      assign(assigns,
        ref: Markdown.ticket_id(ref),
        form: form,
        i: i,
        ticket: assigns.tickets[ref]
      )

    ~H"""
    <OnticWeb.ThreadComponents.ticket_ref
      id={"#{@id}-ticket-#{@i}"}
      ref={@ref}
      form={@form}
      ticket={@ticket}
    />
    """
  end

  @doc """
  The thread's ticket drawer, which a ticket chip opens: over the page
  from the right on the desk and a sheet on the phone, so the thread never
  moves (ontic.web.threads.req.ticket_chips). `drawer` is `%{board: slug,
  path: path, boards: boards, id: id, title: title, detail: AsyncResult}`, whose result is `%{board:,
  ticket:}` or `:missing`. A ticket id in its description opens the drawer
  again on that ticket.
  """
  attr :drawer, :map, required: true
  attr :focus, :any, default: nil

  def ticket_drawer(assigns) do
    detail = assigns.drawer.detail
    found = if detail.ok? and is_map(detail.result), do: detail.result

    assigns =
      assign(assigns,
        depth: length(assigns.drawer[:history] || []),
        found: found,
        missing?: detail.ok? and detail.result == :missing,
        title: if(found, do: ticket_title(found.ticket), else: assigns.drawer.title),
        blockers:
          found && (found[:blockers] || unresolved_blockers(found.board.path, found.ticket)),
        description: found && description_preview(found.ticket["description"] || "", false)
      )

    ~H"""
    <.sheet
      id="ticket-drawer"
      close={if @depth > 0, do: "back_ticket", else: "close_ticket"}
      back={@depth > 0}
      desk={:drawer}
      resizable
      detents={[:medium, :large]}
      key={@drawer.id}
      keep="#shell-ask-sheet, #shell-ask-sheet-scrim, .ink-more"
      pad={false}
      role="dialog"
      aria-labelledby="ticket-drawer-title"
    >
      <header class="flex shrink-0 items-start gap-2 border-b border-line px-4 pt-2 pb-3 desk:pt-4">
        <%!-- A linked ticket owns a history entry on the phone, so the back
             gesture steps back to the ticket before it (docs/design/STYLE.md,
             Phone sheets). --%>
        <span :if={@depth > 0} id="ticket-drawer-step" data-sheet-step class="contents">
          <.button
            id="ticket-drawer-back"
            intent={:tertiary}
            size="sm"
            phx-click="back_ticket"
            data-sheet-back
            class="-my-2"
          >
            <.icon name="hero-chevron-left-mini" class="size-4" /> Back
          </.button>
        </span>
        <Glyphs.kind_glyph :if={@depth == 0} kind={:ticket} class="mt-1 size-4" />
        <h2
          id="ticket-drawer-title"
          class="line-clamp-2 min-w-0 flex-1 text-body leading-body-sm font-semibold text-ink"
        >
          {@title || @drawer.id}
        </h2>
        <.icon_button
          id="ticket-drawer-close"
          icon="hero-x-mark"
          label="Close"
          phx-click="close_ticket"
          class="-my-2 -mr-2"
        />
      </header>
      <div
        id="ticket-drawer-body"
        phx-hook=".TicketScroll"
        data-depth={@depth}
        data-ready={!!@found}
        class="grid min-h-0 min-w-0 flex-1 content-start gap-4 overflow-y-auto overscroll-contain px-4 py-3"
      >
        <p
          :if={@drawer.detail.loading}
          id="ticket-drawer-loading"
          role="status"
          class="flex items-center gap-2 text-graphite"
        >
          <.spinner /> Loading ticket
        </p>
        <.failure
          :if={@drawer.detail.failed}
          id="ticket-drawer-failure"
          failure={failure_info(@title || @drawer.id)}
        >
          Could not read this ticket.
          <:retry>
            <.button
              size="sm"
              phx-click="open_ticket"
              phx-value-board={@drawer.board}
              phx-value-id={@drawer.id}
            >
              Retry
            </.button>
          </:retry>
        </.failure>
        <.refusal :if={@missing?} id="ticket-drawer-missing">
          This ticket is no longer on its board.
        </.refusal>
        <%= if @found do %>
          <.ticket_metadata
            ticket={@found.ticket}
            board={@found.board}
            blockers={@blockers}
            show_ref
            glyph={false}
          />
          <div
            :if={@description != ""}
            id="ticket-drawer-description"
            class="md-prose wrap-anywhere"
            phx-no-format
          ><.ticket_prose id="ticket-drawer-description" text={@description} focus={@focus} boards={@drawer.boards} link={false} /></div>
        <% end %>
      </div>
      <footer
        :if={@found}
        class="flex shrink-0 items-center justify-between gap-2 border-t border-line px-4 pt-2 pb-safe-sheet"
      >
        <.button
          id="ticket-drawer-open"
          navigate={~p"/tickets/#{@found.board.slug}/#{@found.ticket["id"]}"}
          size="sm"
        >
          Open ticket
        </.button>
        <.ask_button
          id="ticket-drawer-ask"
          subject={
            @found.ticket
            |> AskTicket.subject(@found.board, @blockers)
            |> Map.put(:goes, "Its state goes along.")
          }
        />
      </footer>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".TicketScroll">
        export default {
          mounted() { this.offsets = [] },
          beforeUpdate() {
            if (this.el.hasAttribute("data-ready")) this.offsets[Number(this.el.dataset.depth)] = this.el.scrollTop
          },
          updated() {
            const depth = Number(this.el.dataset.depth)
            this.offsets.length = depth + 1
            if (this.el.hasAttribute("data-ready")) this.el.scrollTop = this.offsets[depth] || 0
          }
        }
      </script>
    </.sheet>
    """
  end

  defdelegate priority_number(ticket), to: Ontic.Bw.Workbench

  def priority(ticket) do
    case priority_number(ticket) do
      5 -> nil
      n -> Integer.to_string(n)
    end
  end

  defdelegate blocker_ids(ticket), to: Ontic.Bw.Workbench
  defdelegate unresolved_blockers(path_or_by_id, ticket), to: Ontic.Bw.Workbench

  attr :boards, :list, required: true
  attr :filters, :map, required: true

  # On the phone the page's bar holds the top, so the boards scroll with
  # the page, and a single board needs no switcher.
  def board_bar(assigns) do
    ~H"""
    <nav
      id="ticket-boards"
      data-band="top"
      aria-label="Boards"
      class={[
        "o-edge-fade sticky top-0 layer-header mb-3 flex items-center gap-2 overflow-x-auto border-b border-line bg-canvas py-1 max-desk:static",
        length(@boards) < 2 && !@filters["board"] && "max-desk:hidden"
      ]}
    >
      <.button
        id="tickets-all-boards"
        patch={ticket_index_path(Map.delete(@filters, "board"))}
        size="sm"
        class="shrink-0 whitespace-nowrap"
        intent={:tertiary}
        pressed={if(!@filters["board"], do: true)}
        aria-current={if(!@filters["board"], do: "true")}
      >
        All boards
      </.button>
      <.button
        :for={board <- @boards}
        id={"tickets-board-" <> board.slug}
        patch={ticket_index_path(Map.put(@filters, "board", board.slug))}
        size="sm"
        class="shrink-0 whitespace-nowrap"
        intent={:tertiary}
        pressed={if(@filters["board"] == board.slug, do: true)}
        aria-current={if(@filters["board"] == board.slug, do: "true")}
      >
        {board.name} <.domain_tag :if={board[:domain]} domain={board.domain} />
      </.button>
    </nav>
    """
  end

  attr :boards, :list, required: true
  attr :selected, :string, default: nil
  attr :write, :map, default: nil
  attr :class, :any, default: nil

  def board_actions(assigns) do
    selected_board = Enum.find(assigns.boards, &(&1.slug == assigns.selected))
    selected_board = selected_board || if(length(assigns.boards) == 1, do: hd(assigns.boards))

    assigns =
      assign(assigns, board: selected_board, syncing?: match?(%{kind: :sync}, assigns.write))

    ~H"""
    <div
      :if={@boards != []}
      class={["mb-4 flex flex-wrap items-center gap-2", @class]}
      style="--ticket-sync-menu-width: min(var(--o-layout-pop), calc(100dvw - 2 * var(--o-sp-4)));"
    >
      <.button
        :if={@board}
        id="sync-ticket-board"
        size="sm"
        phx-click="sync-ticket-board"
        phx-value-board={@board.slug}
        disabled={@write != nil}
      >
        {if(@syncing?, do: "Syncing", else: "Sync board")}
      </.button>
      <.button :if={!@board && @syncing?} id="sync-ticket-board" size="sm" disabled>
        Syncing
      </.button>
      <.menu
        :if={!@board && !@write}
        id="sync-ticket-board"
        label="Sync board"
        class="*:last:left-0 *:last:right-auto *:last:max-w-(--ticket-sync-menu-width)!"
      >
        <:trigger label="Sync board" class={menu_trigger_class()}>Sync board</:trigger>
        <:item
          :for={board <- @boards}
          on_pick={JS.push("sync-ticket-board", value: %{board: board.slug})}
        >
          <span class="min-w-0 wrap-anywhere">{board.name}</span>
          <.domain_tag domain={board.domain} />
        </:item>
      </.menu>
      <p
        :if={match?(%{kind: :domain}, @write)}
        id="ticket-board-domain-pending"
        role="status"
        class="flex items-center gap-2 text-meta text-graphite"
      >
        <.spinner /> Changing board domain
      </p>
      <.menu
        :if={match?(%{configured?: false}, @board) && !@write}
        id="ticket-board-domain"
        label="Board domain"
        class="*:last:left-0 *:last:right-auto"
      >
        <:trigger label="Board domain" class={menu_trigger_class()}>
          <.domain_tag domain={@board.domain} />
        </:trigger>
        <:item
          :for={domain <- [:personal, :work]}
          checked={domain == @board.domain}
          on_pick={JS.push("domain-ticket-board", value: %{board: @board.slug, domain: domain})}
        >
          <.domain_tag domain={domain} />
        </:item>
      </.menu>
    </div>
    """
  end

  attr :form, :map, required: true
  attr :boards, :list, required: true
  attr :pending, :boolean, required: true

  def create_form(assigns) do
    assigns =
      assign(assigns, :board, Enum.find(assigns.boards, &(&1.slug == assigns.form[:board].value)))

    ~H"""
    <.form
      for={@form}
      id="ticket-create"
      phx-change="change-ticket-create"
      phx-submit="create-ticket"
      class="grid gap-3"
    >
      <fieldset disabled={@pending} class="grid min-w-0 gap-2">
        <div class="grid min-w-0 gap-2">
          <span class="text-sm font-semibold">Board</span>
          <.menu
            :if={@boards != []}
            id="ticket-board-picker"
            label="Board"
            class="*:last:w-full"
          >
            <:trigger
              label={
                if(@board,
                  do: "#{@board.name}, #{domain_word(@board.domain)}",
                  else: "Choose a board"
                )
              }
              class={menu_trigger_class()}
            >
              <%= if @board do %>
                <span class="flex min-w-0 flex-wrap items-center gap-x-2">
                  <span class="min-w-0 wrap-anywhere">{@board.name}</span>
                  <.domain_tag domain={@board.domain} />
                </span>
              <% else %>
                Choose a board
              <% end %>
            </:trigger>
            <:item
              :for={board <- @boards}
              value={board.slug}
              checked={@board == board}
              on_pick={JS.push("choose-ticket-board", value: %{board: board.slug})}
            >
              <span class="flex min-w-0 flex-wrap items-center gap-x-2">
                <span class="min-w-0 wrap-anywhere">{board.name}</span>
                <.domain_tag domain={board.domain} />
              </span>
            </:item>
          </.menu>
          <p :if={@boards == []} class="text-meta text-graphite">No boards available.</p>
        </div>
        <.ticket_fields
          form={@form}
          creating
        />
        <.ticket_field form={@form} field={:labels} label="Labels" />
        <p class="text-meta text-graphite">Separate labels with commas.</p>
      </fieldset>
      <div>
        <.button
          id="create-ticket"
          type="submit"
          intent={:primary}
          disabled={@pending || @boards == []}
          phx-disable-with="Creating ticket"
        >
          {if(@pending, do: "Creating ticket", else: "Create ticket")}
        </.button>
      </div>
    </.form>
    """
  end

  attr :detail, :map, required: true
  attr :edit, :map, default: nil
  attr :write, :map, default: nil
  attr :lifecycle, :string, default: nil
  attr :comment, :string, required: true
  attr :pick_links?, :boolean, required: true
  attr :dependency_query, :string, required: true

  attr :dependencies_found, :any,
    default: nil,
    doc: "what a linked machine found: {:ok, tickets}, {:error, sentence}, or nil while it looks"

  attr :panel, :boolean, required: true
  slot :link_failure
  slot :inner_block, required: true

  def ticket_editor(assigns) do
    ticket = assigns.detail.ticket

    assigns =
      assign(assigns,
        ticket: ticket,
        closed?: ticket["status"] == "closed",
        deferred?: ticket["status"] == "deferred" || ticket["defer_until"] not in [nil, ""],
        busy?: not is_nil(assigns.write),
        links_word:
          if(dependencies?(assigns.detail.board), do: "labels and dependencies", else: "labels"),
        link_write?: match?(%{kind: kind} when kind in [:label, :dependency], assigns.write),
        comment_form: to_form(%{"text" => assigns.comment}, as: :comment)
      )

    ~H"""
    <%!-- On the phone the ticket reads first: its edit buttons follow the
         description, and an open form still leads. --%>
    <div
      id="ticket-editor"
      phx-hook="LeaveGuard"
      data-leave="Leave without saving your changes?"
      class="max-desk:flex max-desk:flex-col max-desk:gap-3"
    >
      <div class="mb-4 grid min-w-0 gap-3 max-desk:contents">
        <div
          id="ticket-actions"
          class="relative flex flex-wrap items-center gap-2 max-desk:order-1"
        >
          <.button
            :if={!@edit && @ticket["body_loaded?"]}
            id="edit-ticket"
            type="button"
            size="sm"
            phx-click="edit-ticket"
            disabled={@busy?}
          >
            Edit ticket
          </.button>
          <.button
            :if={!@closed? && @lifecycle != "close"}
            id="show-close-ticket"
            intent={:tertiary}
            type="button"
            size="sm"
            phx-click="show-ticket-lifecycle"
            phx-value-action="close"
            disabled={@busy?}
          >
            Close ticket
          </.button>
          <.button
            :if={@closed?}
            id="reopen-ticket"
            intent={:tertiary}
            type="button"
            size="sm"
            phx-click="reopen-ticket"
            disabled={@busy?}
          >
            {if(match?(%{kind: :reopen}, @write), do: "Reopening ticket", else: "Reopen ticket")}
          </.button>
          <.button
            :if={!@closed? && !@deferred? && @lifecycle != "defer"}
            id="show-defer-ticket"
            intent={:tertiary}
            type="button"
            size="sm"
            phx-click="show-ticket-lifecycle"
            phx-value-action="defer"
            disabled={@busy?}
          >
            Defer
          </.button>
          <.button
            :if={!@closed? && @deferred?}
            id="undefer-ticket"
            intent={:tertiary}
            type="button"
            size="sm"
            phx-click="undefer-ticket"
            disabled={@busy?}
          >
            {if(match?(%{kind: :undefer}, @write), do: "Clearing deferral", else: "Undefer")}
          </.button>
          <.button
            id="edit-ticket-links"
            intent={:tertiary}
            type="button"
            size="sm"
            phx-click="toggle-ticket-links"
            pressed={@pick_links?}
            aria-expanded={to_string(@pick_links?)}
            aria-controls="ticket-links-sheet"
            disabled={@busy?}
          >
            {String.capitalize(@links_word)}
          </.button>
          <.sheet
            :if={@pick_links?}
            id="ticket-links-sheet"
            desk={:popover}
            anchor={if(!@panel, do: "#edit-ticket-links")}
            trigger="#edit-ticket-links"
            close="close-ticket-links"
            align={:start}
            follow={!@panel}
            pad={false}
            class="desk:max-w-full overflow-visible!"
            aria-label={String.capitalize(@links_word)}
          >
            <div class="flex items-center justify-between gap-2 border-b border-line px-3">
              <h3 class="text-body-sm font-semibold">
                {String.capitalize(@links_word)}
              </h3>
              <.icon_button
                id="close-ticket-links"
                icon="hero-x-mark"
                label={"Close " <> @links_word}
                phx-click="close-ticket-links"
              />
            </div>
            <.ticket_link_editor
              detail={@detail}
              query={@dependency_query}
              found={@dependencies_found}
              busy={@busy?}
            >
              <.ticket_update_pending :if={@link_write?} kind={@write.kind} />
              {render_slot(@link_failure)}
            </.ticket_link_editor>
          </.sheet>
        </div>

        <.ticket_lifecycle
          :if={@lifecycle}
          action={@lifecycle}
          write_kind={@write && @write.kind}
        />
        <.ticket_edit_form
          :if={@edit}
          edit={@edit}
          closed={@closed?}
          write_kind={@write && @write.kind}
        />
        <.ticket_update_pending
          :if={match?(%{kind: :undo}, @write) || (@link_write? && !@pick_links?)}
          kind={@write.kind}
        />
      </div>

      {render_slot(@inner_block)}

      <.form
        for={@comment_form}
        id="ticket-comment"
        phx-change="change-ticket-comment"
        phx-submit="post-ticket-comment"
        class="grid gap-2 border-t border-line pt-4 pb-4 max-desk:order-2"
      >
        <div class="flex justify-between gap-2">
          <h3 class="font-semibold">Add a comment</h3>
          <.lamp :if={@comment != ""} id="ticket-comment-unsaved" kind="turn">Not saved</.lamp>
        </div>
        <.input
          field={@comment_form[:text]}
          type="textarea"
          aria-label="Comment"
          rows="3"
          data-saved=""
          dirty={@comment != ""}
          disabled={@busy?}
          required
        />
        <div>
          <.button
            id="post-ticket-comment"
            type="submit"
            size="sm"
            disabled={@busy?}
            phx-disable-with="Posting comment"
          >
            {if(match?(%{kind: :comment}, @write), do: "Posting comment", else: "Post comment")}
          </.button>
        </div>
      </.form>
    </div>
    """
  end

  attr :action, :string, required: true
  attr :write_kind, :atom, default: nil

  defp ticket_lifecycle(assigns) do
    closing? = assigns.action == "close"
    field = if closing?, do: :reason, else: :until

    assigns =
      assign(assigns,
        form: to_form(%{}, as: :lifecycle),
        field: field,
        busy: assigns.write_kind != nil,
        submitting?: to_string(assigns.write_kind) == assigns.action,
        event: assigns.action <> "-ticket",
        label: if(closing?, do: "Reason (optional)", else: "Defer until"),
        submit: if(closing?, do: "Close ticket", else: "Defer ticket"),
        pending: if(closing?, do: "Closing ticket", else: "Deferring ticket")
      )

    ~H"""
    <.form
      for={@form}
      id={"ticket-lifecycle-" <> @action}
      phx-submit={@event}
      class="grid gap-2 rounded-lg border border-line p-3"
    >
      <.input
        field={@form[@field]}
        type={if(@field == :until, do: "date", else: "text")}
        label={@label}
        required={@field == :until}
        readonly={@busy}
      />
      <div class="flex flex-wrap gap-2">
        <.button id={@event} type="submit" disabled={@busy} phx-disable-with={@pending}>
          {if(@submitting?, do: @pending, else: @submit)}
        </.button>
        <.button type="button" intent={:tertiary} phx-click="cancel-ticket-lifecycle" disabled={@busy}>
          Cancel
        </.button>
      </div>
    </.form>
    """
  end

  attr :edit, :map, required: true
  attr :write_kind, :atom, default: nil
  attr :closed, :boolean, required: true

  defp ticket_edit_form(assigns) do
    assigns =
      assign(assigns,
        form: to_form(assigns.edit.draft, as: :ticket),
        busy: assigns.write_kind != nil,
        dirty?: assigns.edit.draft != assigns.edit.saved
      )

    ~H"""
    <.form
      for={@form}
      id="ticket-edit"
      phx-change="change-ticket-edit"
      phx-submit="save-ticket"
      class="grid gap-3 rounded-lg border border-line p-3"
    >
      <div class="flex justify-between gap-2">
        <h3 class="font-semibold">Edit ticket</h3>
        <.lamp :if={@dirty?} id="ticket-edit-unsaved" kind="turn">Not saved</.lamp>
      </div>
      <fieldset disabled={@busy} class="grid min-w-0 gap-2">
        <.ticket_fields form={@form} saved={@edit.saved} closed={@closed} />
      </fieldset>
      <div class="flex flex-wrap gap-2">
        <.button
          id="save-ticket"
          type="submit"
          disabled={@busy || !@dirty?}
          phx-disable-with="Saving changes"
        >
          {if(@write_kind == :edit, do: "Saving changes", else: "Save changes")}
        </.button>
        <.button
          id="cancel-ticket-edit"
          type="button"
          intent={:tertiary}
          phx-click="cancel-ticket-edit"
          disabled={@busy}
        >
          Cancel
        </.button>
      </div>
    </.form>
    """
  end

  attr :form, :map, required: true
  attr :saved, :map, default: nil
  attr :creating, :boolean, default: false
  attr :closed, :boolean, default: false

  defp ticket_fields(assigns) do
    ~H"""
    <.ticket_field form={@form} saved={@saved} field={:title} label="Title" required />
    <.ticket_field
      form={@form}
      saved={@saved}
      field={:description}
      label="Description"
      type="textarea"
      rows="5"
    />
    <div class="grid gap-x-3 sm:grid-cols-2">
      <.ticket_field
        form={@form}
        saved={@saved}
        field={:priority}
        label="Priority"
        options={Enum.map(0..4, &{"P#{&1}", to_string(&1)})}
      />
      <.ticket_field
        form={@form}
        saved={@saved}
        field={:type}
        label="Type"
        prompt="Choose a type"
        options={ticket_types(@form[:type].value)}
      />
      <.ticket_field
        :if={!@creating && !@closed}
        form={@form}
        saved={@saved}
        field={:status}
        label="Status"
        options={[{"Open", "open"}, {"In progress", "in_progress"}, {"Deferred", "deferred"}]}
      />
      <.ticket_field
        :if={!@creating}
        form={@form}
        saved={@saved}
        field={:assignee}
        label="Assignee"
      />
      <.ticket_field form={@form} saved={@saved} field={:due} label="Due date" />
      <.ticket_field
        :if={!@closed}
        form={@form}
        saved={@saved}
        field={:defer}
        label="Defer until"
      />
      <.ticket_field form={@form} saved={@saved} field={:parent} label="Parent ticket ID" />
    </div>
    """
  end

  defp ticket_types(current) do
    types = ~w(task bug feature epic chore)
    types = if current in [nil, ""] or current in types, do: types, else: types ++ [current]
    Enum.map(types, &{word(&1), &1})
  end

  attr :form, :map, required: true
  attr :saved, :map, default: nil
  attr :field, :atom, required: true
  attr :label, :string, required: true
  attr :type, :string, default: "text"
  attr :rows, :string, default: nil
  attr :options, :list, default: nil, doc: "the values it picks from; nil for a typed field"
  attr :prompt, :string, default: nil
  attr :required, :boolean, default: false

  defp ticket_field(assigns) do
    saved = assigns.saved && Map.get(assigns.saved, Atom.to_string(assigns.field), "")
    value = assigns.form[assigns.field]

    assigns =
      assign(assigns,
        value: value,
        original: saved,
        dirty?: saved != nil && (value.value || "") != saved
      )

    ~H"""
    <.picker
      :if={@options}
      field={@value}
      label={@label}
      options={@options}
      prompt={@prompt}
      saved={@original}
      dirty={@dirty?}
    />
    <.input
      :if={!@options}
      field={@value}
      label={@label}
      type={@type}
      rows={@rows}
      required={@required}
      data-saved={@original}
      dirty={@dirty?}
    />
    """
  end

  attr :kind, :atom, required: true

  defp ticket_update_pending(assigns) do
    ~H"""
    <p
      id="ticket-update-pending"
      role="status"
      class="flex items-center gap-2 text-meta text-graphite"
    >
      <.spinner /> {if(@kind == :undo, do: "Undoing change", else: "Updating ticket")}
    </p>
    """
  end

  # A linked machine takes dependencies once its Ontic says so.
  defp dependencies?(%{machine: _name} = board), do: board.dependencies?
  defp dependencies?(_here), do: true

  attr :detail, :map, required: true
  attr :query, :string, required: true
  attr :found, :any, required: true
  attr :busy, :boolean, required: true
  slot :inner_block, required: true

  defp ticket_link_editor(assigns) do
    %{board: board, ticket: ticket} = assigns.detail
    attached = ticket["labels"] || []
    labels = assigns.detail[:labels] || Store.board(board.path).labels
    blockers = blocker_ids(ticket)
    blocked = ticket["blocks"] || []

    candidates =
      Enum.reject(candidates(board, assigns.query, assigns.found), &(&1["id"] == ticket["id"]))

    assigns =
      assign(assigns,
        added: Enum.sort(attached),
        available: Enum.sort(labels -- attached),
        dependencies?: dependencies?(board),
        blockers: Enum.map(blockers, &dependency_row(assigns.detail, &1)),
        blocked: Enum.map(blocked, &dependency_row(assigns.detail, &1)),
        candidates: candidates,
        searched: searched(board, assigns.query, assigns.found, candidates),
        search: to_form(%{"q" => assigns.query}, as: :dependency),
        label_form: to_form(%{}, as: :label)
      )

    ~H"""
    <section id="ticket-link-editor" class="grid min-w-0 gap-4 px-3 pt-3 pb-safe-sheet desk:pb-3">
      {render_slot(@inner_block)}
      <div class="grid gap-2">
        <h3 :if={@dependencies?} class="font-semibold">Labels</h3>
        <.form for={@label_form} id="ticket-new-label" phx-submit="add-ticket-label">
          <.input field={@label_form[:name]} label="New label" disabled={@busy} required />
          <.button id="add-ticket-label-name" size="sm" type="submit" disabled={@busy}>
            Add label
          </.button>
        </.form>
        <fieldset disabled={@busy} class="grid min-w-0 gap-2 sm:grid-cols-2">
          <.menu :if={@available != []} id="ticket-label-add" label="Add existing label" up>
            <:trigger label="Add existing label" class={menu_trigger_class()}>
              Add existing label
            </:trigger>
            <:item
              :for={label <- @available}
              value={label}
              on_pick={JS.push("ticket-label", value: %{action: "add", label: label})}
            >
              {label}
            </:item>
          </.menu>
          <.menu :if={@added != []} id="ticket-label-remove" label="Remove label">
            <:trigger label="Remove label" class={menu_trigger_class()}>Remove label</:trigger>
            <:item
              :for={label <- @added}
              value={label}
              on_pick={JS.push("ticket-label", value: %{action: "remove", label: label})}
            >
              {label}
            </:item>
          </.menu>
        </fieldset>
      </div>
      <div :if={@dependencies?} class="grid gap-2">
        <h3 class="font-semibold">Dependencies</h3>
        <.form
          for={@search}
          id="ticket-find-dependency"
          phx-change="find-ticket-dependency"
          phx-submit="find-ticket-dependency"
        >
          <.input
            field={@search[:q]}
            type="search"
            label="Find a ticket"
            phx-debounce="150"
            disabled={@busy}
          />
        </.form>
        <p :if={@searched} id="ticket-dependency-searched" class="text-meta text-graphite">
          {@searched}
        </p>
        <fieldset disabled={@busy} class="grid min-w-0 gap-2 sm:grid-cols-2">
          <.dependency_menu
            :for={
              {side, existing, add, remove} <- [
                {"blocker", @blockers, "Add blocker", "Remove blocker"},
                {"blocked", @blocked, "Add blocked ticket", "Remove blocked ticket"}
              ]
            }
            side={side}
            candidates={@candidates}
            existing={existing}
            add={add}
            remove={remove}
          />
        </fieldset>
      </div>
    </section>
    """
  end

  # The tickets on a board here are at hand. A linked machine was asked for those on its own.
  defp candidates(%{machine: _name}, _query, {:ok, found}), do: found
  defp candidates(%{machine: _name}, _query, _none), do: []

  defp candidates(%{path: path}, query, _found) do
    query = String.downcase(String.trim(query))

    if query == "" do
      []
    else
      Store.list_tickets(path)
      |> Enum.filter(fn row ->
        String.contains?(String.downcase(ticket_title(row)), query) ||
          String.contains?(String.downcase(row["id"]), query)
      end)
      |> Enum.sort_by(&ticket_title/1)
      |> Enum.take(31)
    end
  end

  defp searched(_board, "", _found, _candidates), do: nil
  defp searched(%{machine: _name}, _query, {:error, why}, _candidates), do: why

  defp searched(%{machine: name}, query, nil, _candidates),
    do: if(String.trim(query) != "", do: "Searching on #{name}.")

  defp searched(_board, _query, _found, []), do: "No tickets match."
  defp searched(_board, _query, _found, _candidates), do: nil

  defp dependency_row(detail, id), do: %{"id" => id, "title" => dependency_title(detail, id)}

  attr :side, :string, required: true
  attr :candidates, :list, required: true
  attr :existing, :list, required: true
  attr :add, :string, required: true
  attr :remove, :string, required: true

  defp dependency_menu(assigns) do
    assigns =
      assign(assigns,
        add_rows:
          Enum.reject(assigns.candidates, fn row ->
            Enum.any?(assigns.existing, &(&1["id"] == row["id"]))
          end),
        remove_rows: assigns.existing
      )

    ~H"""
    <.menu
      :for={{action, label, rows} <- [{"add", @add, @add_rows}, {"remove", @remove, @remove_rows}]}
      :if={rows != []}
      id={"ticket-dep-#{action}-#{@side}"}
      label={label}
      up
    >
      <:trigger label={label} class={menu_trigger_class()}>{label}</:trigger>
      <:item
        :for={row <- rows}
        value={row["id"]}
        on_pick={JS.push("ticket-dependency", value: %{action: action, side: @side, id: row["id"]})}
      >
        <span class="min-w-0 wrap-anywhere">{row["title"] || "Unavailable ticket"}</span>
        <OnticWeb.ObjectComponents.ref_after ref={row["id"]} />
      </:item>
    </.menu>
    """
  end

  @doc "The look of a picker menu's trigger: a bordered field-width button with its chevron."
  def menu_trigger_class do
    "inline-flex min-h-(--o-hit) w-full items-center justify-between gap-2 rounded-md border border-edge px-3 text-left text-meta font-semibold not-disabled:hover:bg-hover disabled:cursor-not-allowed disabled:opacity-50 desk:min-h-(--o-control)"
  end

  attr :form, :map, required: true
  attr :filters, :map, required: true
  attr :selection, :any, required: true
  attr :source, :boolean, required: true, doc: "whether any board feeds the list"
  attr :statuses, :list, required: true
  attr :sorts, :list, required: true
  attr :types, :list, required: true
  attr :labels, :list, required: true

  def ticket_filters(assigns) do
    ~H"""
    <.filter_bar
      id="ticket-filters"
      form={@form}
      source={@source}
      search="Search tickets"
      clear={JS.patch(ticket_index_path(Map.take(@filters, ["board"]), @selection))}
      phx-change="filter-tickets"
      phx-submit="filter-tickets"
    >
      <:filter field={:status} label="Status" options={@statuses} show_default />
      <:filter field={:priority} label="Priority" options={priority_options()} />
      <:filter
        field={:type}
        label="Type"
        options={[{"Any type", ""} | Enum.map(@types, &{word(&1), &1})]}
      />
      <:filter field={:label} label="Label" options={label_options(@labels)} />
      <:filter field={:sort} label="Sort by" options={@sorts} sort />
    </.filter_bar>
    """
  end

  @doc "The Priority filter's options, any first."
  def priority_options, do: [{"Any priority", ""} | Enum.map(0..4, &{"P#{&1}", to_string(&1)})]

  @doc "The Label filter's options, any first."
  def label_options(labels), do: [{"Any label", ""} | Enum.map(labels, &{&1, &1})]

  @doc """
  The worker running on a ticket on `board_path`: queued, starting or with
  a live session, else nil. A ticket's detail and its row's menu read it.
  """
  @spec live_worker(String.t(), String.t()) :: Ontic.Workers.Worker.t() | nil
  def live_worker(ref, board_path) do
    with %{status: status, ticket_ref: handle} = worker <-
           Ontic.Bw.TicketKey.worker(board_path, ref),
         true <- status in [:queued, :starting] || Ontic.Runtime.live?({:worker, handle}) do
      worker
    else
      _none -> nil
    end
  end

  @doc """
  What a ticket row's menu needs (ontic.web.shell.req.row_menus), read
  when it opens: the ticket's ref, its page and its link, and whether
  Start worker applies (a ticket not closed with no live worker).
  `board` carries the board's slug and path.
  """
  @spec ticket_ctx(map(), map(), String.t(), map()) :: map()
  def ticket_ctx(board, ticket, dom, params) do
    ref = ticket["id"]
    path = "/tickets/" <> board.slug <> "/" <> ref

    %{
      dom: dom,
      x: point(params["x"]),
      y: point(params["y"]),
      ref: ref,
      path: path,
      start:
        if !board[:machine] and ticket["status"] != "closed" and
             live_worker(ref, board.path) == nil do
          "/workers?" <> URI.encode_query(start: "worker", ticket: ref, board: board.slug)
        end
    }
  end

  defp point(n) when is_integer(n), do: n
  defp point(n) when is_float(n), do: round(n)
  defp point(_n), do: 0

  attr :id, :string, required: true
  attr :ctx, :map, required: true
  attr :close, :any, required: true, doc: "the event or JS that closes it"

  @doc """
  A ticket row's context menu: Open ticket, Start worker while it applies,
  Copy ref and Copy link. Every item has a tap home: the row's arrow opens
  the ticket's page, which carries Start worker and its ref.
  """
  def ticket_menu(assigns) do
    ~H"""
    <.context_menu
      id={@id}
      label="Ticket actions"
      x={@ctx.x}
      y={@ctx.y}
      close={@close}
      opener={@ctx.dom}
    >
      <:item id={@id <> "-open"} icon="hero-arrow-right-mini" navigate={@ctx.path}>
        Open ticket
      </:item>
      <:item :if={@ctx.start} id={@id <> "-start"} icon="hero-play-mini" navigate={@ctx.start}>
        Start worker
      </:item>
      <:item
        id={@id <> "-copy-ref"}
        icon="hero-hashtag-mini"
        copy={@ctx.ref}
        on_pick={JS.push("shell_copied", value: %{what: "ref"})}
      >
        Copy ref
      </:item>
      <:item
        id={@id <> "-copy-link"}
        icon="hero-link-mini"
        copy={@ctx.path}
        copy_here
        on_pick={JS.push("shell_copied", value: %{what: "link"})}
      >
        Copy link
      </:item>
    </.context_menu>
    """
  end

  attr :id, :string, required: true
  attr :card, :map, required: true

  attr :prefix, :string,
    default: "ticket-",
    doc: "starts the row's ids, so a second list on the page never repeats one"

  @doc """
  A ticket's row: its title, board and ref, and its lamp. A list of one
  board's tickets sets `card.show_board` false, so no row repeats it. The row patches
  to `card.patch`, or with `card.click` (a JS command) selects the ticket
  in place; the arrow opens its own page.
  """
  def ticket_row(assigns) do
    ~H"""
    <li id={@id} class="flex items-stretch gap-1 hover:bg-hover">
      <.link
        id={@prefix <> "row-" <> @card.key}
        patch={@card[:patch]}
        phx-click={@card[:click]}
        aria-current={if(@card.current?, do: "true")}
        class={[
          current_bar(:row),
          "flex min-w-0 flex-1 items-start gap-2 px-3 py-3"
        ]}
      >
        <Glyphs.kind_glyph kind={:ticket} class="mt-1 size-4" />
        <%!-- On the phone the lamp ends the meta line, so a row is its
             title and one line under it. --%>
        <span class="flex min-w-0 flex-1 flex-col items-start gap-1 max-desk:flex-row max-desk:flex-wrap max-desk:items-center max-desk:gap-x-2 max-desk:gap-y-0.5 desk:flex-row desk:items-center desk:gap-4">
          <span class="grid min-w-0 flex-1 gap-0.5 max-desk:contents">
            <span class="line-clamp-2 wrap-anywhere text-body-sm font-semibold text-ink max-desk:w-full">
              {ticket_title(@card.ticket)}
            </span>
            <span class="flex flex-wrap items-center gap-x-2 gap-y-0.5 text-caption text-graphite">
              <span :if={@card[:show_board] != false}>{@card.board.name}</span>
              <.domain_tag
                :if={@card[:show_board] != false and @card.board[:domain]}
                domain={@card.board.domain}
              />
              <OnticWeb.ObjectComponents.ref_after ref={@card.ticket["id"]} />
            </span>
          </span>
          <.ticket_lamp ticket={@card.ticket} blockers={@card.blockers} />
        </span>
      </.link>
      <.ask_button
        id={@prefix <> @card.key <> "-ask"}
        subject={AskTicket.subject(@card.ticket, @card.board, @card.blockers)}
        beside={@id}
        class="mt-1 self-start desk:mt-0 desk:self-center"
      />
      <.icon_button
        id={@prefix <> "show-" <> @card.key}
        icon="hero-arrow-right"
        label={"Open #{ticket_title(@card.ticket)} on its own page"}
        navigate={~p"/tickets/#{@card.board.slug}/#{@card.ticket["id"]}"}
        class="mt-1 self-start desk:mt-0 desk:self-center"
      />
    </li>
    """
  end

  attr :board, :map, required: true

  def board_failure(assigns) do
    ~H"""
    <.failure
      id={"tickets-failure-" <> @board.slug}
      failure={failure_info(@board.name)}
      class="mb-4"
    >
      Could not read tickets from {@board.name}.
      <:retry><.button size="sm" phx-click="retry-boards">Retry</.button></:retry>
    </.failure>
    """
  end

  attr :name, :string, required: true
  attr :text, :string, required: true

  @doc "Why a linked machine's tickets, or one board of it, do not show."
  def linked_note(assigns) do
    ~H"""
    <p
      id={"tickets-linked-" <> @name}
      role="status"
      class="mb-3 flex items-start gap-2 text-body-sm text-graphite"
    >
      <.icon name="hero-server-stack-mini" class="mt-0.5 size-4 shrink-0" />
      <span class="min-w-0 wrap-anywhere">{@text}</span>
    </p>
    """
  end

  attr :state, :atom, required: true
  attr :why, :string, default: nil, doc: "why a linked machine's ticket is `:unavailable`"
  attr :panel, :boolean, default: false

  def detail_state(assigns) do
    ~H"""
    <p :if={@state == :loading} id="ticket-loading" role="status" class="flex gap-2 text-graphite">
      <.spinner /> Loading ticket
    </p>
    <.refusal :if={@state == :missing} id="ticket-unavailable">
      This ticket is unavailable.
      <.link :if={!@panel} navigate={~p"/tickets"} class="underline">Browse tickets</.link>
    </.refusal>
    <.refusal :if={@state == :unavailable} id="ticket-linked-unavailable">{@why}</.refusal>
    <.failure :if={@state == :failed} id="ticket-read-failed" failure={failure_info("Ticket")}>
      Could not read this ticket.
      <:retry><.button size="sm" phx-click="retry-boards">Retry</.button></:retry>
    </.failure>
    """
  end

  attr :detail, :map, required: true
  attr :body, :any, required: true
  attr :github, :any, required: true
  attr :worker, :any, required: true
  attr :history, :any, required: true
  attr :history_open?, :boolean, required: true
  attr :full_description?, :boolean, required: true
  attr :comment_limit, :integer, required: true
  attr :panel, :boolean, default: false

  attr :focus, :any, default: nil

  attr :boards, :list, required: true

  def ticket_detail(assigns) do
    %{board: board, ticket: ticket} = assigns.detail
    description = ticket["description"] || ""

    comments =
      List.wrap(ticket["comments"])
      |> Enum.sort_by(&comment_time/1, :desc)

    assigns =
      assign(assigns,
        board: board,
        ticket: ticket,
        blockers: assigns.detail[:blockers] || unresolved_blockers(board.path, ticket),
        description: description_preview(description, assigns.full_description?),
        truncated?: !assigns.full_description? && byte_size(description) > @description_cap,
        comments: Enum.take(comments, assigns.comment_limit),
        earlier?: length(comments) > assigns.comment_limit,
        dependencies: dependencies(assigns.detail, ticket)
      )

    ~H"""
    <article id="ticket-detail" class="grid min-w-0 gap-5 pb-4">
      <.ticket_metadata
        ticket={@ticket}
        board={@board}
        blockers={@blockers}
        show_ref={@panel}
      />
      <div
        :if={@panel || !@board[:machine] || github_url(@github)}
        class="flex flex-wrap items-center gap-2"
      >
        <.button
          :if={!@worker && !@board[:machine]}
          id="ticket-start-worker"
          navigate={~p"/workers?#{%{start: "worker", ticket: @ticket["id"], board: @board.slug}}"}
          size="sm"
        >
          Start worker
        </.button>
        <.button
          :if={@worker && !worker_waiting?(@worker)}
          id="ticket-worker"
          navigate={~p"/chat/#{@worker.ticket_ref}"}
          size="sm"
        >
          Open worker thread
        </.button>
        <%!-- A queued or starting worker has no thread yet, so its button opens
             the worker's card, and its state reads beside it. --%>
        <.button
          :if={@worker && worker_waiting?(@worker)}
          id="ticket-worker"
          navigate={"/workers#worker-" <> @worker.ticket_ref}
          size="sm"
        >
          Open worker
        </.button>
        <.lamp
          :if={@worker && worker_waiting?(@worker)}
          id="ticket-worker-state"
          kind={if(@worker.status == :starting, do: "live", else: "quiet")}
          variant={:text}
        >
          {worker_state_text(@worker)}
        </.lamp>
        <.button
          :if={@panel}
          id="ticket-panel-full-page"
          intent={:tertiary}
          navigate={~p"/tickets/#{@board.slug}/#{@ticket["id"]}"}
          size="sm"
        >
          Open full page
        </.button>
        <.button
          :if={github_url(@github)}
          id="ticket-open-github"
          intent={:tertiary}
          href={github_url(@github)}
          target="_blank"
          rel="noopener noreferrer"
          size="sm"
        >
          Open on GitHub <.icon name="hero-arrow-top-right-on-square-mini" class="size-4" />
        </.button>
      </div>

      <div
        :if={@ticket["due"] || @ticket["defer_until"]}
        class="flex flex-wrap gap-x-4 gap-y-1 text-body-sm text-ink-2"
      >
        <span :if={@ticket["due"]}>Due {Stamp.date(@ticket["due"])}</span>
        <span :if={@ticket["defer_until"]}>Deferred until {Stamp.date(@ticket["defer_until"])}</span>
      </div>

      <p
        :if={!@ticket["body_loaded?"] && !(@body && @body.failed)}
        role="status"
        class="flex items-center gap-2 text-graphite"
      >
        <.spinner /> Loading description and comments
      </p>
      <.failure
        :if={@body && @body.failed}
        id="ticket-body-failure"
        failure={failure_info(ticket_title(@ticket))}
      >
        Could not read the description and comments.
        <:retry><.button size="sm" phx-click="retry-ticket">Retry</.button></:retry>
      </.failure>

      <section :if={@description != ""} aria-label="Description" class="min-w-0">
        <div id="ticket-description" class="md-prose wrap-anywhere" phx-no-format><.ticket_prose
            id="ticket-description"
            focus={@focus}
            boards={@boards}
            text={@description}
          /></div>
        <.button
          :if={@truncated?}
          id="show-full-description"
          phx-click="full-description"
          intent={:tertiary}
        >
          Show full description
        </.button>
      </section>

      <section
        :for={{label, tickets} <- @dependencies}
        :if={tickets != []}
        class="grid min-w-0 gap-1.5"
      >
        <h3 class="text-body-sm font-semibold text-ink">{label}</h3>
        <ul class="grid gap-1">
          <li :for={{id, title} <- tickets} class="min-w-0">
            <.link
              :if={title}
              navigate={~p"/tickets/#{@board.slug}/#{id}"}
              class="grid min-h-(--o-hit) grid-cols-ticket-dependency items-center gap-2 rounded-sm pr-1 text-body-sm hover:bg-hover desk:min-h-0 desk:py-1"
            >
              <Glyphs.kind_glyph kind={:ticket} />
              <span class="flex min-w-0 flex-wrap items-baseline gap-x-2">
                <span class="wrap-anywhere">{title}</span>
                <OnticWeb.ObjectComponents.ref_after ref={id} />
              </span>
              <.icon name="hero-chevron-right-micro" class="size-4 shrink-0 text-icon" />
            </.link>
            <OnticWeb.ObjectComponents.ref_after :if={!title} ref={id} />
          </li>
        </ul>
      </section>

      <section
        :if={@ticket["body_loaded?"] && @comments != []}
        aria-labelledby="ticket-comments-title"
      >
        <h3 id="ticket-comments-title" class="mb-2 text-body-sm font-semibold text-ink">Comments</h3>
        <ol id="ticket-comments" class="divide-y divide-line">
          <li
            :for={{comment, index} <- Enum.with_index(@comments)}
            class="grid min-w-0 gap-2 py-3"
          >
            <% own_comment? = Ontic.Identity.owner_name?(comment["author"]) %>
            <div class="flex flex-wrap items-center gap-x-2 text-meta text-graphite">
              <.who :if={own_comment?} actor={:owner} class="font-semibold text-ink">
                You
              </.who>
              <OnticWeb.ShellComponents.named_author
                :if={!own_comment?}
                name={comment["author"]}
              />
              <span>{display_time(comment["timestamp"])}</span>
            </div>
            <div class="md-prose wrap-anywhere" phx-no-format><.ticket_prose
                id={"ticket-comment-#{index}"}
                focus={@focus}
                boards={@boards}
                text={comment["text"] || comment["body"]}
              /></div>
          </li>
        </ol>
        <.button
          :if={@earlier?}
          id="show-earlier-comments"
          phx-click="earlier-comments"
          intent={:tertiary}
        >
          Show earlier
        </.button>
      </section>

      <.history_fold history={@history} open?={@history_open?} title={ticket_title(@ticket)} />
    </article>
    """
  end

  attr :ticket, :map, required: true
  attr :board, :map, required: true
  attr :blockers, :list, required: true
  attr :show_ref, :boolean, default: false
  attr :home, :boolean, default: false
  attr :glyph, :boolean, default: true, doc: "false where a header already wears the ticket mark"

  def ticket_metadata(assigns) do
    decision = if assigns.home, do: decision_preview(assigns.ticket)
    assigns = assign(assigns, :decision, decision)

    ~H"""
    <div id={if(!@home, do: "ticket-metadata")} class="grid gap-2 text-meta font-medium">
      <div :if={@decision} data-ticket-decision class="grid min-w-0 gap-1">
        <p class="wrap-anywhere text-body text-ink">{@decision.text}</p>
        <div
          :if={@decision.author || @decision.time != ""}
          class="flex flex-wrap items-center gap-x-2 text-meta text-graphite"
        >
          <OnticWeb.ShellComponents.named_author :if={@decision.author} name={@decision.author} />
          <span :if={@decision.time != ""}>{@decision.time}</span>
        </div>
      </div>
      <div class="flex flex-wrap items-center gap-x-3 gap-y-1">
        <span class="inline-flex flex-wrap items-center gap-2 text-ink-2">
          <Glyphs.kind_glyph :if={@glyph} kind={:ticket} />
          {@board.name}
          <.domain_tag :if={@board[:domain]} domain={@board.domain} />
        </span>
        <.ticket_lamp ticket={@ticket} blockers={@blockers} status_only={@home} />
        <span :if={priority(@ticket)} class="text-graphite">Priority P{priority(@ticket)}</span>
        <OnticWeb.ObjectComponents.ref_after :if={@show_ref} ref={@ticket["id"]} />
      </div>
      <ul
        :if={@ticket["labels"] != []}
        aria-label="Labels"
        class="flex flex-wrap gap-x-3 gap-y-1 text-meta text-graphite"
      >
        <li :for={label <- @ticket["labels"]} class="wrap-anywhere">{label}</li>
      </ul>
      <p :if={@home && @blockers != []} class="text-meta text-graphite">
        Blocked by {length(@blockers)}
      </p>
    </div>
    """
  end

  defp worker_waiting?(worker), do: worker.status in [:queued, :starting]

  defp worker_state_text(%{status: :starting}), do: "Worker starting"
  defp worker_state_text(_queued), do: "Worker queued, all #{Ontic.Workers.cap()} slots busy"

  @doc "A ticket status as a word, such as \"In progress\"."
  def status_word(status), do: status |> status() |> elem(1)

  attr :status, :string, required: true

  @doc "A ticket status as a text lamp: its glyph and word in the status's color."
  def status_lamp(assigns) do
    {kind, word} = status(assigns.status)
    assigns = assign(assigns, kind: kind, word: word)

    ~H"""
    <.lamp kind={@kind} variant={:text}>{@word}</.lamp>
    """
  end

  attr :ticket, :map, required: true
  attr :blockers, :list, required: true
  attr :status_only, :boolean, default: false

  defp ticket_lamp(assigns) do
    status =
      cond do
        assigns.ticket["status"] == "closed" ->
          status("closed")

        !assigns.status_only && Ontic.Attention.Bw.waiting?(assigns.ticket) ->
          {"turn", "Your call"}

        !assigns.status_only && assigns.blockers != [] ->
          {"quiet", "Blocked by #{length(assigns.blockers)}"}

        true ->
          status(assigns.ticket["status"])
      end

    assigns = assign(assigns, kind: elem(status, 0), word: elem(status, 1))

    ~H"""
    <.lamp kind={@kind} variant={:text}>{@word}</.lamp>
    """
  end

  attr :history, :any, required: true
  attr :open?, :boolean, required: true
  attr :title, :string, required: true

  defp history_fold(assigns) do
    ~H"""
    <section class="border-t border-line pt-2">
      <.button
        id="toggle-ticket-history"
        class="-ml-2 min-h-(--o-hit)! px-2!"
        type="button"
        intent={:tertiary}
        phx-click="toggle-ticket-history"
        aria-expanded={to_string(@open?)}
        aria-controls="ticket-history"
      >
        <.icon name={if(@open?, do: "hero-chevron-down", else: "hero-chevron-right")} class="size-4" />
        History
      </.button>
      <div id="ticket-history" hidden={!@open?}>
        <p :if={@history && @history.loading} role="status" class="flex gap-2 text-graphite">
          <.spinner /> Loading history
        </p>
        <.failure
          :if={@history && @history.failed}
          id="ticket-history-failure"
          failure={failure_info(@title)}
        >
          Could not read ticket history.
          <:retry><.button size="sm" phx-click="retry-ticket-history">Retry</.button></:retry>
        </.failure>
        <p :if={@history && @history.ok? && @history.result == []} class="text-body-sm text-graphite">
          No changes to show.
        </p>
        <ul :if={@history && @history.ok?} class="divide-y divide-line text-body-sm">
          <li :for={entry <- @history.result} class="grid gap-0.5 py-2">
            <span class="wrap-anywhere text-ink">{entry["intent"] || "Updated ticket"}</span>
            <span class="text-meta text-graphite">{display_time(entry["timestamp"])}</span>
          </li>
        </ul>
      </div>
    </section>
    """
  end

  # A linked machine sends the titles with its ticket.
  defp dependencies(detail, ticket) do
    [
      {"Parent", List.wrap(ticket["parent"])},
      {"Subtasks", List.wrap(ticket["children"])},
      {"Blocked by", blocker_ids(ticket)},
      {"Blocks", List.wrap(ticket["blocks"])}
    ]
    |> Enum.map(fn {label, ids} ->
      {label,
       Enum.map(ids, fn id ->
         {id, dependency_title(detail, id)}
       end)}
    end)
  end

  defp dependency_title(%{titles: titles}, id),
    do: if(Map.has_key?(titles, id), do: ticket_title(%{"title" => titles[id]}))

  defp dependency_title(%{board: %{path: path}}, id),
    do: if(found = Store.get_summary(path, id), do: ticket_title(found))

  defp status("in_progress"), do: {"live", "In progress"}
  defp status("closed"), do: {"done", "Closed"}
  defp status("deferred"), do: {"quiet", "Deferred"}
  defp status("open"), do: {"quiet", "Open"}
  defp status(_other), do: {"quiet", "Unknown status"}

  defp word(value), do: value |> String.replace("_", " ") |> String.capitalize()

  defp decision_preview(ticket) do
    labels = Enum.map_join(Ontic.Identity.board_labels(), "|", &Regex.escape/1)

    marker =
      ~r/^[-#*>\x60 ]*(?:decision request|decision needed|ask|question|#{labels})[*\x60 ]*[:–—-]\s*[* ]*(.+)/imu

    comments =
      (ticket["comments"] || [])
      |> Enum.reverse()
      |> Enum.sort_by(&comment_time/1, :desc)

    Enum.find_value(comments, fn comment ->
      case Regex.run(marker, comment_text(comment), capture: :all_but_first) do
        [ask] -> preview(ask, comment)
        nil -> nil
      end
    end) ||
      Enum.find_value(comments, fn comment ->
        unless (comment["author"] || "") =~ ~r/(?:\bbot$|\[bot\]$|^system\b|^ontic$)/i do
          text = comment_text(comment)
          question = Enum.find(String.split(text, "\n"), &String.contains?(&1, "?"))
          preview(question || text, comment)
        end
      end) || preview(ticket["snippet"], %{})
  end

  defp comment_text(comment) do
    (comment["text"] || comment["body"] || "")
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(
      &(&1 =~
          ~r/^(?:Advances:|Verification:|PR opened:|Pull request:|Labels?:|Commit:|Status:|Checks passed\b|https?:\/\/\S+$|(?:Added|Removed) label\b|bw label\b)/i)
    )
    |> Enum.join("\n")
  end

  defp preview(text, comment) do
    case plain_excerpt(text) do
      "" ->
        nil

      excerpt ->
        short =
          if String.length(excerpt) > 280, do: String.slice(excerpt, 0, 279) <> "…", else: excerpt

        %{text: short, author: comment["author"], time: display_time(comment["timestamp"])}
    end
  end

  defp plain_excerpt(text) when is_binary(text) and text != "" do
    with {:ok, document} <- MDEx.parse_document(text) do
      nodes =
        case Enum.find(document, &match?(%MDEx.Paragraph{}, &1)) do
          nil -> document
          paragraph -> %MDEx.Document{nodes: [paragraph]}
        end

      nodes
      |> Enum.map_join(fn
        %MDEx.Text{literal: text} -> text
        %MDEx.Code{literal: text} -> text
        %MDEx.SoftBreak{} -> " "
        %MDEx.LineBreak{} -> " "
        _ -> ""
      end)
      |> String.trim()
    else
      _ -> ""
    end
  end

  defp plain_excerpt(_text), do: ""

  defp description_preview(text, false) when byte_size(text) > @description_cap do
    case :unicode.characters_to_binary(binary_part(text, 0, @description_cap)) do
      {:incomplete, valid, _tail} -> valid
      valid when is_binary(valid) -> valid
    end
  end

  defp description_preview(text, _expanded?), do: text

  defp comment_time(comment) do
    case parse_time(comment["timestamp"]) do
      {:ok, at} -> DateTime.to_unix(at, :microsecond)
      _ -> 0
    end
  end

  defp display_time(value) do
    case parse_time(value) do
      {:ok, at} -> Stamp.stamp(at)
      _ -> ""
    end
  end

  defp parse_time(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _offset} -> {:ok, at}
      _ -> Stamp.parse_local(value)
    end
  end

  defp parse_time(_value), do: :error

  defp github_url(%{ok?: true, result: "https://" <> _ = url}), do: url
  defp github_url(_result), do: nil

  defp failure_info(what),
    do: %{what: what, error: "Could not read tickets.", modules: ["Ontic.Bw"]}
end
