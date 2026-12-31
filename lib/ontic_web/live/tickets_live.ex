defmodule OnticWeb.TicketsLive do
  use OnticWeb, :live_view

  import OnticWeb.ShellComponents, only: [page: 1, page_head: 1]
  import OnticWeb.TicketComponents

  require Logger

  alias Ontic.{Bw, Workers}
  alias Ontic.Bw.{Changes, Listing, Normalize, Store}
  alias Ontic.Fleet.{Peer, Protocol, Tickets}
  alias OnticWeb.Live.Shell
  alias Phoenix.LiveView.AsyncResult

  @page_size 50
  @coalesce_ms 300
  # A machine on an older Ontic does not say when a ticket changes there, and one that gave no
  # answer may give one now. An open page asks these again.
  @ask_again_ms to_timeout(second: 30)
  @linked_max 500

  @statuses [
    {"Active", ""},
    {"All statuses", "all"},
    {"Open", "open"},
    {"In progress", "in_progress"},
    {"Deferred", "deferred"},
    {"Closed", "closed"},
    {"Blocked", "blocked"},
    {"Needs you", "needs-you"}
  ]
  @sorts [{"Last updated", ""}, {"Priority", "priority"}, {"Title", "title"}]
  @fields Listing.filters()
  @links [links: false]
  @ticket_fields ~w(title description priority type status assignee due defer parent)a
  @undo_window to_timeout(second: 20)
  @info_window to_timeout(second: 5)

  @doc false
  def board_for_slug(slug), do: Enum.find(Store.boards(), &(&1.slug == slug))

  @impl Phoenix.LiveView
  def mount(_params, _session, socket) do
    if connected?(socket) do
      for topic <- ["bw", "bw:tickets", "workers", Workers.Server.topic()],
          do: Phoenix.PubSub.subscribe(Ontic.PubSub, topic)

      Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.tickets_topic())
      Process.send_after(self(), :ask_linked_again, @ask_again_ms)
    end

    {:ok,
     socket
     |> assign(
       cards: %{},
       write: nil,
       write_failure: nil,
       info_toast: nil,
       undo_toast: nil,
       partial_create: nil,
       create_fields: nil,
       pick_links?: false,
       dependency_query: "",
       dependencies_found: nil,
       edit: nil,
       comment: "",
       lifecycle: nil,
       reload?: false,
       selection: nil,
       source: nil,
       detail: nil,
       worker: nil,
       body: nil,
       github: nil,
       history: nil,
       history_open?: false,
       full_description?: false,
       comment_limit: 20,
       linked: %{},
       asked: nil,
       linked_boards: [],
       linked_notes: [],
       linked_loading?: false,
       unavailable: nil,
       ctx: nil
     )
     |> stream_configure(:tickets, dom_id: &("ticket-card-" <> &1.key))
     |> stream(:tickets, [])}
  end

  @impl Phoenix.LiveView
  def handle_params(params, _uri, socket) do
    action = socket.assigns.live_action
    filters = recognized_params(params, ["board" | @fields])

    same? = socket.assigns[:filters] == filters
    limit = if same?, do: socket.assigns.limit, else: @page_size
    asked? = same? && socket.assigns.asked == action

    selection =
      case {action, params} do
        {:show, %{"board" => slug, "id" => id}} -> {slug, id}
        {:index, %{"ticket" => ref}} -> parse_selection(ref)
        _ -> nil
      end

    socket =
      socket
      |> reset_editor(selection)
      |> assign(filters: filters, limit: limit, selection: selection)
      |> prepare_create(action, params)

    socket =
      if connected?(socket) do
        socket |> ask_linked(asked?) |> reload()
      else
        assign(socket,
          boards: [],
          failures: [],
          warming?: true,
          unknown_board?: false,
          form: to_form(Map.take(filters, @fields), as: :filters),
          status_options: @statuses,
          sort_options: @sorts,
          type_options: [],
          label_options: [],
          closed_hidden: 0,
          empty?: false,
          more?: false,
          detail_state: if(selection, do: :loading, else: :none)
        )
      end

    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_event("filter-tickets", %{"filters" => params}, socket) do
    filters =
      socket.assigns.filters
      |> Map.take(["board"])
      |> Map.merge(recognized_params(params, @fields))

    {:noreply, push_patch(socket, to: ticket_index_path(filters, socket.assigns.selection))}
  end

  def handle_event("more-tickets", _params, socket) do
    {:noreply,
     socket
     |> update(:limit, &(&1 + @page_size))
     |> ask_linked_rest()
     |> load_index(Store.boards())}
  end

  def handle_event("retry-boards", _params, socket) do
    Store.warm()
    {:noreply, socket}
  end

  def handle_event("full-description", _params, socket),
    do: {:noreply, assign(socket, full_description?: true)}

  def handle_event("earlier-comments", _params, socket),
    do: {:noreply, update(socket, :comment_limit, &(&1 + 20))}

  def handle_event("toggle-ticket-history", _params, %{assigns: %{detail: detail}} = socket)
      when not is_nil(detail) do
    socket = update(socket, :history_open?, &(!&1))

    if socket.assigns.history_open? && is_nil(socket.assigns.history) do
      {:noreply, history_read(socket, detail)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("retry-ticket-history", _params, %{assigns: %{detail: detail}} = socket)
      when not is_nil(detail),
      do: {:noreply, history_read(socket, detail)}

  def handle_event(
        "retry-ticket",
        _params,
        %{assigns: %{detail: %{board: %{path: path}, ticket: %{"id" => id}}}} = socket
      ),
      do: {:noreply, body_read(socket, path, id)}

  def handle_event("change-ticket-create", %{"ticket" => params}, socket) do
    {:noreply, update(socket, :create_fields, &Map.merge(&1, params))}
  end

  def handle_event("choose-ticket-board", %{"board" => slug}, %{assigns: assigns} = socket)
      when assigns.live_action == :new and is_map(assigns.create_fields) and is_nil(assigns.write) do
    {:noreply, update(socket, :create_fields, &Map.put(&1, "board", slug))}
  end

  def handle_event("create-ticket", %{"ticket" => params}, %{assigns: assigns} = socket)
      when assigns.live_action == :new and is_nil(assigns.partial_create) do
    socket = update(socket, :create_fields, &Map.merge(&1, params))

    params = Map.put(params, "labels", labels(params["labels"]))

    case new_ticket_board(socket.assigns) do
      nil ->
        {:noreply, assign(socket, write_failure: %{kind: :create, refusal: "Choose a board."})}

      %{slug: slug} = board ->
        {:noreply, change(socket, :create, slug, board, nil, params)}
    end
  end

  def handle_event("edit-ticket", _params, %{assigns: %{detail: %{ticket: ticket}}} = socket) do
    saved = ticket_fields(ticket)
    {:noreply, assign(socket, edit: %{saved: saved, draft: saved})}
  end

  def handle_event("cancel-ticket-edit", _params, socket),
    do: {:noreply, assign(socket, edit: nil)}

  def handle_event(
        "change-ticket-edit",
        %{"ticket" => params},
        %{assigns: %{edit: edit}} = socket
      )
      when not is_nil(edit) do
    {:noreply,
     assign(socket,
       edit: %{edit | draft: Map.merge(edit.draft, Map.take(params, Map.keys(edit.saved)))}
     )}
  end

  def handle_event("save-ticket", %{"ticket" => params}, %{assigns: %{edit: edit}} = socket)
      when not is_nil(edit) do
    draft = Map.merge(edit.draft, Map.take(params, Map.keys(edit.saved)))
    changed = Map.reject(draft, fn {key, value} -> edit.saved[key] == value end)
    socket = assign(socket, edit: %{edit | draft: draft})

    if changed == %{} do
      {:noreply, socket}
    else
      ticket_write(socket, :edit, changed)
    end
  end

  def handle_event("change-ticket-comment", %{"comment" => %{"text" => text}}, socket),
    do: {:noreply, assign(socket, comment: text)}

  def handle_event("post-ticket-comment", %{"comment" => %{"text" => text}}, socket) do
    socket = assign(socket, comment: text)
    ticket_write(socket, :comment, %{"text" => text})
  end

  def handle_event("toggle-ticket-links", _params, socket),
    do: {:noreply, update(socket, :pick_links?, &(!&1))}

  def handle_event("close-ticket-links", _params, socket),
    do: {:noreply, assign(socket, pick_links?: false)}

  # The tickets here are at hand. The board of a linked machine is searched there.
  def handle_event("find-ticket-dependency", %{"dependency" => %{"q" => query}}, socket) do
    socket = assign(socket, dependency_query: query, dependencies_found: nil)

    case socket.assigns.detail do
      %{board: %{machine: _name, changes?: true} = board} ->
        if String.trim(query) == "",
          do: {:noreply, cancel_async(socket, :dependencies_found)},
          else:
            {:noreply,
             start_async(socket, :dependencies_found, fn -> Tickets.search(board, query) end)}

      _here ->
        {:noreply, socket}
    end
  end

  def handle_event("add-ticket-label", %{"label" => %{"name" => name}}, socket),
    do: ticket_write(socket, :label, %{"add" => [String.trim(name)]})

  def handle_event("ticket-label", %{"action" => action, "label" => label}, socket)
      when action in ["add", "remove"],
      do: ticket_write(socket, :label, %{action => [label]})

  def handle_event(
        "ticket-dependency",
        %{"action" => action, "id" => other, "side" => side},
        socket
      )
      when action in ["add", "remove"] and side in ["blocker", "blocked"],
      do:
        ticket_write(socket, :dependency, %{"action" => action, "side" => side, "other" => other})

  def handle_event("show-ticket-lifecycle", %{"action" => action}, socket)
      when action in ["close", "defer"],
      do: {:noreply, assign(socket, lifecycle: action)}

  def handle_event("cancel-ticket-lifecycle", _params, socket),
    do: {:noreply, assign(socket, lifecycle: nil)}

  def handle_event("close-ticket", %{"lifecycle" => %{"reason" => reason}}, socket),
    do: ticket_write(socket, :close, %{"reason" => reason})

  def handle_event("reopen-ticket", _params, socket),
    do: ticket_write(socket, :reopen, %{})

  def handle_event("defer-ticket", %{"lifecycle" => %{"until" => until}}, socket),
    do: ticket_write(socket, :defer, %{"until" => until})

  def handle_event("undefer-ticket", _params, socket),
    do: ticket_write(socket, :undefer, %{})

  def handle_event("sync-ticket-board", %{"board" => slug}, socket) do
    case board_for_slug(slug) do
      %{path: path} ->
        {:noreply, write(socket, :sync, slug, path, fn -> Bw.sync(:owner, path, @links) end)}

      nil ->
        {:noreply, change_board(socket, slug, :sync, :sync_board, %{})}
    end
  end

  def handle_event("domain-ticket-board", %{"board" => slug, "domain" => domain}, socket)
      when domain in ["work", "personal"] do
    case board_for_slug(slug) do
      %{configured?: false, path: path} ->
        domain = if domain == "work", do: :work, else: :personal

        {:noreply,
         write(socket, :domain, slug, path, fn -> Bw.set_board_domain(:owner, path, domain) end)}

      %{} ->
        {:noreply, socket}

      nil ->
        {:noreply, change_board(socket, slug, :domain, :board_domain, %{"to" => domain})}
    end
  end

  def handle_event("undo-ticket", %{"key" => key}, %{assigns: assigns} = socket) do
    case assigns.undo_toast do
      %{key: ^key, expires: expires, checkpoint: checkpoint} when is_nil(assigns.write) ->
        socket = assign(socket, undo_toast: nil)

        if System.monotonic_time(:millisecond) < expires do
          {board, id, before} = checkpoint
          {:noreply, change(socket, :undo, {board.slug, id}, board, id, before)}
        else
          {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("dismiss-ticket-toast", %{"key" => key}, socket),
    do: {:noreply, clear_toast(socket, key)}

  # A ticket row's context menu (ontic.web.shell.req.row_menus): the row's
  # card is in @cards, and its board and live worker are read as it opens.
  def handle_event("ctx_open", %{"row" => "ticket-card-" <> key = dom} = params, socket) do
    ctx =
      with {_index, card} <- socket.assigns.cards[key],
           %{} = board <- board_for_slug(card.board.slug) || linked(card.board) do
        ticket_ctx(board, card.ticket, dom, params)
      else
        _gone -> nil
      end

    {:noreply, assign(socket, :ctx, ctx)}
  end

  def handle_event("ctx_close", _params, socket), do: {:noreply, assign(socket, :ctx, nil)}

  def handle_event(_event, _params, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_info({:bw_tickets_changed, _path, _ids, _sha}, socket), do: coalesce(socket)
  def handle_info({:bw_board_state, _path, _state}, socket), do: coalesce(socket)

  def handle_info(:reload_tickets, socket),
    do: {:noreply, socket |> assign(reload?: false) |> reload()}

  def handle_info({:workers, :activity, ref}, %{assigns: %{selection: {_slug, ref}}} = socket),
    do: {:noreply, refresh_worker(socket)}

  def handle_info({:ledger_changed, %{tables: tables}}, socket) do
    socket = if "workers" in tables, do: refresh_worker(socket), else: socket
    if "bw_boards" in tables, do: coalesce(socket), else: {:noreply, socket}
  end

  # The shell says so when a linked machine comes, goes or changes.
  def handle_info(:fleet_refreshed, socket),
    do:
      {:noreply,
       socket |> ask_linked(true) |> ask_missing_ticket() |> refresh_worker() |> reload()}

  def handle_info(:ask_linked_again, socket) do
    Process.send_after(self(), :ask_linked_again, @ask_again_ms)
    silent? = fn name -> not Protocol.knows?(Ontic.Fleet.Store.get(name), :tickets_event) end

    {:noreply,
     socket
     |> ask_linked_again(fn name, page -> page.failed != nil or silent?.(name) end)
     |> ask_linked_ticket(&(socket.assigns.detail == nil or silent?.(&1)))}
  end

  def handle_info({:linked_tickets_changed, name}, socket) do
    {:noreply,
     socket
     |> ask_linked_again(fn machine, _page -> machine == name end)
     |> ask_linked_ticket(&(&1 == name))}
  end

  def handle_info({:expire_ticket_toast, key}, socket),
    do: {:noreply, clear_toast(socket, key)}

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_async(:ticket_write, result, socket) do
    write = socket.assigns.write
    socket = assign(socket, write: nil)

    case result do
      {:ok, result} -> finish_write(socket, write, result)
      {:exit, reason} -> finish_write(socket, write, {:error, reason})
    end
  end

  def handle_async({:linked, key}, result, socket) do
    case socket.assigns.linked do
      %{^key => was} ->
        {:noreply, socket |> linked_page(key, was, result) |> show_linked()}

      _unlinked ->
        {:noreply, socket}
    end
  end

  def handle_async(
        :linked_ticket,
        {:ok, {source, answer}},
        %{assigns: %{source: source}} = socket
      ),
      do: {:noreply, linked_ticket(socket, answer)}

  def handle_async(
        :linked_ticket,
        {:exit, _reason},
        %{assigns: %{source: {:linked, name, _, _}}} = socket
      ),
      do: {:noreply, linked_ticket(socket, {:error, Tickets.words(name, :unreadable)})}

  def handle_async(:linked_ticket, _left, socket), do: {:noreply, socket}

  def handle_async(:dependencies_found, {:ok, found}, socket),
    do: {:noreply, assign(socket, dependencies_found: found)}

  def handle_async(:dependencies_found, {:exit, {:shutdown, _cancelled}}, socket),
    do: {:noreply, socket}

  def handle_async(:dependencies_found, {:exit, _reason}, socket),
    do: {:noreply, assign(socket, dependencies_found: {:error, "The search stopped. Try again."})}

  def handle_async(key, _result, %{assigns: assigns} = socket)
      when key in [:body, :github, :history] and is_nil(:erlang.map_get(key, assigns)),
      do: {:noreply, socket}

  def handle_async(:body, {:ok, {:ok, %{"id" => _id} = raw}}, socket) do
    %{detail: detail, body: body} = socket.assigns
    ticket = Normalize.ticket(raw)

    full =
      detail.ticket
      |> Map.merge(ticket)
      |> Map.merge(Map.take(detail.ticket, ~w(blocked_by blocks children parent)))
      |> Map.put("body_loaded?", true)

    {:noreply, assign(socket, detail: %{detail | ticket: full}, body: AsyncResult.ok(body, true))}
  end

  def handle_async(key, {:ok, {:ok, result}}, socket) when key in [:github, :history],
    do: {:noreply, assign(socket, key, AsyncResult.ok(socket.assigns[key], result))}

  def handle_async(:github, {:ok, :bare}, socket),
    do: {:noreply, assign(socket, :github, AsyncResult.ok(socket.assigns.github, nil))}

  def handle_async(key, _result, socket) when key in [:body, :github, :history] do
    Logger.warning("Ticket #{key} read failed")
    {:noreply, assign(socket, key, AsyncResult.failed(socket.assigns[key], :unavailable))}
  end

  defp prepare_create(%{assigns: %{create_fields: nil}} = socket, :new, params) do
    boards = Store.boards()
    board = params["board"] || if(length(boards) == 1, do: hd(boards).slug, else: "")

    fields = %{
      "board" => board,
      "parent" => params["parent"] || "",
      "priority" => "2",
      "type" => "task"
    }

    assign(socket, create_fields: fields)
  end

  defp prepare_create(socket, _action, _params), do: socket

  defp reset_editor(%{assigns: %{selection: selection}} = socket, selection), do: socket

  defp reset_editor(socket, _selection),
    do:
      assign(socket,
        edit: nil,
        comment: "",
        lifecycle: nil,
        write_failure: nil,
        pick_links?: false,
        dependency_query: "",
        dependencies_found: nil
      )

  defp ticket_fields(ticket) do
    Map.new(@ticket_fields, fn key ->
      name = Atom.to_string(key)
      value = if key == :defer, do: ticket["defer_until"], else: ticket[name]
      {name, to_string(value || "")}
    end)
  end

  defp labels(nil), do: []

  defp labels(value),
    do: value |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

  defp ticket_write(%{assigns: %{detail: %{board: board} = detail}} = socket, kind, params) do
    if changes?(detail),
      do:
        {:noreply,
         change(socket, kind, socket.assigns.selection, board, detail.ticket["id"], params)},
      else: {:noreply, socket}
  end

  defp ticket_write(socket, _kind, _params), do: {:noreply, socket}

  # A ticket here, or one on a linked machine that takes changes from here.
  defp changes?(%{board: %{machine: _name} = board}), do: board.changes?
  defp changes?(_here), do: true

  defp change(socket, kind, target, board, id, params) do
    write(socket, kind, target, board[:path] || board.name, fn ->
      with {:ok, %{checkpoint: %{} = before} = done} <- make_change(board, kind, id, params),
           do: {:ok, %{done | checkpoint: {board, id, before}}}
    end)
  end

  # A board of a linked machine, which does it there.
  defp change_board(socket, slug, kind, act, params) do
    case Enum.find(syncing(socket.assigns.linked_boards), &(&1.slug == slug)) do
      nil ->
        socket

      board ->
        write(socket, kind, slug, board.name, fn -> Tickets.change(board, act, nil, params) end)
    end
  end

  defp syncing(boards), do: Enum.filter(boards, & &1.syncs?)

  # The linked board that is picked, once its machine named it.
  defp picked_there(boards, slug), do: Enum.find(boards, &(&1.slug == slug))

  defp make_change(%{path: path}, kind, id, params), do: Changes.run(kind, path, id, params)
  defp make_change(board, kind, id, params), do: Tickets.change(board, kind, id, params)

  # The board picked for a new ticket, here or on a linked machine.
  defp new_ticket_board(%{create_fields: %{"board" => slug}, linked_boards: linked}) do
    board_for_slug(slug) || Enum.find(linked, &(&1.slug == slug && &1.changes?))
  end

  defp write(%{assigns: %{write: nil}} = socket, kind, target, path, run) do
    socket
    |> assign(write: %{kind: kind, target: target, path: path}, write_failure: nil)
    |> start_async(:ticket_write, run)
  end

  defp write(socket, _kind, _target, _path, _run), do: socket

  defp finish_write(socket, %{kind: :create, target: slug}, {:ok, %{"id" => id}}) do
    {:noreply,
     socket
     |> assign(create_fields: nil)
     |> info_toast("Ticket created.")
     |> push_patch(to: ticket_index_path(%{"board" => slug}, {slug, id}))}
  end

  defp finish_write(
         socket,
         %{kind: :create, target: slug, path: path},
         {:error, {:partial_create, ticket, why}}
       ) do
    Logger.warning("Adding labels to a new ticket failed: #{inspect(why)}")
    id = ticket["id"]
    failure = failure_details("Adding labels to a new ticket", why, path, {slug, id})
    {:noreply, assign(socket, partial_create: %{slug: slug, id: id, failure: failure})}
  end

  defp finish_write(socket, %{kind: :undo}, {:error, :changed_since}),
    do: {:noreply, info_toast(socket, "It changed after you acted, so Undo did nothing.")}

  defp finish_write(socket, %{kind: kind, target: target}, {:ok, result}) do
    socket = socket |> reload() |> clear_draft(kind, target) |> after_linked_write(target)

    case result do
      %{checkpoint: checkpoint, unblocked: unblocked} when kind in [:close, :reopen] ->
        message = write_message(kind, unblocked)

        {:noreply,
         if(checkpoint,
           do: undo_toast(socket, message, checkpoint),
           else: info_toast(socket, message)
         )}

      _ ->
        {:noreply, info_toast(socket, write_message(kind, 0))}
    end
  end

  # The machine may have made the change before the line broke, so the page looks again.
  defp finish_write(socket, %{kind: kind, target: target}, {:error, {:linked, why}}) do
    {:noreply,
     socket
     |> assign(write_failure: %{kind: kind, refusal: why})
     |> after_linked_write(target)}
  end

  defp finish_write(socket, %{kind: kind, target: target, path: path}, {:error, reason}) do
    Logger.warning("Ticket #{kind} failed: #{inspect(reason)}")
    message = write_error_message(kind)

    failure =
      case Changes.refusal(kind, reason) do
        nil -> %{message: message, details: failure_details(message, reason, path, target)}
        refusal -> %{refusal: refusal}
      end

    {:noreply, assign(socket, write_failure: Map.put(failure, :kind, kind))}
  end

  defp clear_draft(%{assigns: %{selection: target}} = socket, :edit, target),
    do: assign(socket, edit: nil)

  defp clear_draft(%{assigns: %{selection: target, detail: detail}} = socket, :comment, target) do
    socket = assign(socket, comment: "")

    case detail do
      %{board: %{path: path}, ticket: %{"id" => id}} -> body_read(socket, path, id)
      _linked_or_gone -> socket
    end
  end

  defp clear_draft(%{assigns: %{selection: target}} = socket, kind, target)
       when kind in [:close, :defer],
       do: assign(socket, lifecycle: nil)

  defp clear_draft(socket, _kind, _target), do: socket

  defp after_linked_write(%{assigns: %{source: {:linked, _, board, id}}} = socket, {slug, id}) do
    if String.ends_with?(slug, "--" <> board) do
      socket
      |> assign(history: nil, history_open?: false)
      |> ask_linked_again()
      |> ask_linked_ticket()
    else
      socket
    end
  end

  defp after_linked_write(socket, _target), do: ask_linked_again(socket)

  defp failure_details(what, reason, path, target) do
    records = [{"board", path}]
    records = if is_tuple(target), do: records ++ [{"ticket", elem(target, 1)}], else: records

    %{
      what: what,
      error: if(is_binary(reason), do: reason, else: inspect(reason)),
      at: DateTime.utc_now(),
      records: records,
      modules: ["Ontic.Bw"]
    }
  end

  defp write_message(:close, 0), do: "Ticket closed."
  defp write_message(:close, 1), do: "Ticket closed. 1 ticket unblocked."
  defp write_message(:close, count), do: "Ticket closed. #{count} tickets unblocked."
  defp write_message(:reopen, _), do: "Ticket reopened."
  defp write_message(:edit, _), do: "Changes saved."
  defp write_message(:label, _), do: "Labels updated."
  defp write_message(:dependency, _), do: "Dependencies updated."
  defp write_message(:comment, _), do: "Comment posted."
  defp write_message(:defer, _), do: "Ticket deferred."
  defp write_message(:undefer, _), do: "Deferral cleared."
  defp write_message(:sync, _), do: "Board synced."
  defp write_message(:domain, _), do: "Board domain changed."
  defp write_message(:undo, _), do: "Undone."

  defp info_toast(socket, message),
    do: assign(socket, :info_toast, new_toast(message, @info_window))

  defp undo_toast(socket, message, checkpoint) do
    toast = Map.put(new_toast(message, @undo_window), :checkpoint, checkpoint)
    assign(socket, :undo_toast, toast)
  end

  defp new_toast(message, duration) do
    key = Integer.to_string(System.unique_integer([:positive]))
    Process.send_after(self(), {:expire_ticket_toast, key}, duration)
    %{key: key, message: message, expires: System.monotonic_time(:millisecond) + duration}
  end

  defp clear_toast(socket, key) do
    Enum.reduce([:info_toast, :undo_toast], socket, fn field, socket ->
      if match?(%{key: ^key}, socket.assigns[field]), do: assign(socket, field, nil), else: socket
    end)
  end

  defp recognized_params(params, fields) when is_map(params) do
    Map.filter(Map.take(params, fields), fn {_key, value} ->
      is_binary(value) && String.trim(value) != ""
    end)
  end

  defp recognized_params(_params, _fields), do: %{}

  defp parse_selection(ref) when is_binary(ref) do
    case String.split(ref, ":", parts: 2) do
      [slug, id] when slug != "" and id != "" -> {slug, id}
      _ -> {"", ""}
    end
  end

  defp parse_selection(_ref), do: {"", ""}

  defp coalesce(%{assigns: %{reload?: true}} = socket), do: {:noreply, socket}

  defp coalesce(socket) do
    Process.send_after(self(), :reload_tickets, @coalesce_ms)
    {:noreply, assign(socket, reload?: true)}
  end

  defp reload(socket) do
    boards = Store.boards()

    socket =
      if socket.assigns.live_action == :index,
        do: load_index(socket, boards),
        else: assign(socket, boards: boards)

    load_detail(socket, boards)
  end

  defp load_index(socket, boards) do
    %{filters: filters, selection: selection, limit: limit, linked: linked} = socket.assigns
    visible = Enum.filter(boards, &(filters["board"] in [nil, &1.slug]))
    found = Listing.read(visible, filters)
    there = Map.values(linked)
    linked_boards = Enum.flat_map(there, & &1.boards)
    loading? = Enum.any?(there, & &1.loading?)
    warming? = awaiting_registry?(boards) || warming?(visible)

    # The same ticket can be on a board of two machines. The one here counts.
    here = MapSet.new(found.rows, &same_ticket/1)

    others =
      there
      |> Enum.flat_map(& &1.rows)
      |> Enum.reject(&(same_ticket(&1) in here))
      |> Enum.uniq_by(&same_ticket/1)

    shown =
      (found.rows ++ others)
      |> Listing.sort(filters["sort"])
      |> Enum.take(limit)
      |> Enum.map(fn %{board: board, ticket: ticket, blockers: blockers} ->
        id = ticket["id"]

        %{
          key: ticket_key(board.slug, id),
          ticket: Map.take(ticket, ~w(id title status type priority labels blocked_by)),
          board: Map.take(board, [:slug, :name, :domain, :machine, :way, :lead]),
          blockers: blockers,
          current?: selection == {board.slug, id},
          patch: ticket_index_path(filters, {board.slug, id})
        }
      end)

    closed = found.closed + sum(there, :closed)

    socket
    |> assign(
      boards: boards,
      linked_boards: linked_boards,
      linked_notes: linked_notes(linked, filters["board"]),
      linked_loading?: loading?,
      failures: Enum.filter(visible, &(&1.state in [:missing, :error])),
      warming?: warming?,
      unknown_board?: unknown_board?(filters["board"], boards, linked),
      form: to_form(Map.take(filters, @fields), as: :filters),
      status_options: @statuses,
      sort_options: @sorts,
      type_options: options([filters["type"]], found.types, there, :types),
      label_options: options([filters["label"]], found.labels, there, :labels),
      closed_hidden: if(filters["status"] in ["all", "closed"], do: 0, else: closed),
      empty?: shown == [] && !loading?,
      more?: found.total + sum(there, :total) > limit
    )
    |> put_cards(shown)
  end

  defp same_ticket(%{ticket: ticket}), do: {ticket["id"], ticket["created"]}
  defp sum(there, field), do: there |> Enum.map(&Map.fetch!(&1, field)) |> Enum.sum()

  defp unknown_board?(nil, _boards, _linked), do: false

  defp unknown_board?(slug, boards, linked) do
    case linked_board(slug, boards) do
      nil ->
        boards != [] && !Enum.any?(boards, &(&1.slug == slug))

      {machine, _board} ->
        there = for {{^machine, _domain}, page} <- linked, do: page

        !Enum.any?(there, &(&1.loading? || &1.failed)) &&
          !Enum.any?(there, fn page -> Enum.any?(page.boards, &(&1.slug == slug)) end)
    end
  end

  ## Linked machines

  defp show_linked(%{assigns: %{live_action: :new, linked: linked}} = socket),
    do: assign(socket, linked_boards: linked |> Map.values() |> Enum.flat_map(& &1.boards))

  defp show_linked(socket), do: load_index(socket, Store.boards())

  # What each linked machine has shown of each domain so far, by {machine, domain}.
  @nothing %{boards: [], rows: [], total: 0, closed: 0, types: [], labels: []}

  # Asks each machine for its first page. With `same?` only those that could not be asked
  # before, or were not there.
  defp ask_linked(%{assigns: %{live_action: action}} = socket, same?)
       when action in [:index, :new] do
    was = socket.assigns.linked

    asked =
      for %{name: name, domains: domains} = machine <- Tickets.machines(),
          domain <- domains,
          into: %{},
          do: {{name, domain}, ask_state(was[{name, domain}], machine, same?)}

    for {key, %{ask?: true}} <- asked, reduce: assign(socket, linked: asked, asked: action) do
      socket -> ask_page(socket, key, 0, socket.assigns.limit)
    end
  end

  defp ask_linked(socket, _same?), do: assign(socket, asked: nil)

  defp ask_state(%{machine: %{way: way}} = was, %{way: way}, true), do: %{was | ask?: false}

  defp ask_state(_was, %{way: way} = machine, _same?) when way in [:offline, :outdated] do
    Map.merge(@nothing, %{
      machine: machine,
      ask?: false,
      loading?: false,
      failed: Tickets.words(machine.name, way)
    })
  end

  defp ask_state(was, machine, _same?) do
    boards = if was, do: was.boards, else: []

    Map.merge(@nothing, %{
      machine: machine,
      ask?: true,
      loading?: true,
      failed: nil,
      boards: boards
    })
  end

  # The next page of each machine that has more than it has shown.
  defp ask_linked_rest(socket) do
    for {key, page} <- socket.assigns.linked, reduce: socket do
      socket -> ask_rest(socket, key, page)
    end
  end

  defp ask_rest(%{assigns: %{limit: limit}} = socket, key, page) do
    have = length(page.rows)
    if have < min(limit, page.total), do: ask_page(socket, key, have, limit - have), else: socket
  end

  # Asks the machines again for what the page shows of them, or those that `which` picks.
  defp ask_linked_again(socket, which \\ fn _machine, _page -> true end)

  defp ask_linked_again(%{assigns: %{live_action: :index}} = socket, which) do
    for {{name, _domain} = key, %{machine: %{way: way}, rows: rows} = page} <-
          socket.assigns.linked,
        way in [:direct, :line],
        which.(name, page),
        reduce: socket do
      socket -> ask_page(socket, key, 0, max(length(rows), @page_size))
    end
  end

  defp ask_linked_again(socket, _which), do: socket

  defp ask_page(socket, {name, domain} = key, offset, limit) do
    %{filters: filters, boards: boards, linked: %{^key => %{machine: machine}}} =
      Map.put_new(socket.assigns, :boards, Store.boards())

    # With another machine's board picked, and for a new ticket, only the names of the boards
    # there are asked for.
    {limit, params} =
      case filters["board"] && linked_board(filters["board"], boards) do
        _any when socket.assigns.live_action == :new -> {0, %{}}
        nil when is_map_key(filters, "board") -> {0, %{}}
        nil -> {limit, %{}}
        {^name, board} -> {limit, %{"board" => board}}
        _another -> {0, %{}}
      end

    params =
      filters
      |> Map.take(@fields)
      |> Map.merge(params)
      |> Map.merge(%{"offset" => offset, "limit" => min(limit, @linked_max)})

    start_async(socket, {:linked, key}, fn ->
      {offset, limit > 0, Tickets.list(machine, domain, params)}
    end)
  end

  defp linked_page(socket, key, was, {:ok, {offset, wanted?, {:ok, page}}}) do
    page = if wanted?, do: page, else: Map.merge(@nothing, %{boards: page.boards})
    rows = if offset == 0, do: page.rows, else: was.rows ++ page.rows
    page = Map.merge(was, %{page | rows: rows}) |> Map.merge(%{loading?: false, failed: nil})
    socket = put_linked(socket, key, page)
    if length(rows) > offset, do: ask_rest(socket, key, page), else: socket
  end

  defp linked_page(socket, key, was, {:ok, {_offset, _wanted?, {_refused, why}}}),
    do: put_linked(socket, key, failed(was, why))

  defp linked_page(socket, {name, _domain} = key, was, {:exit, reason}) do
    Logger.warning("Reading the tickets of #{name} failed: #{inspect(reason)}")
    put_linked(socket, key, failed(was, Tickets.words(name, :unreadable)))
  end

  defp failed(was, why),
    do: was |> Map.merge(@nothing) |> Map.merge(%{loading?: false, failed: why})

  defp put_linked(socket, key, page), do: update(socket, :linked, &Map.put(&1, key, page))

  # A machine with no answer, and a board it cannot read itself. A picked board of another
  # machine leaves them out.
  defp linked_notes(linked, board) do
    linked =
      if board,
        do: Map.filter(linked, fn {{name, _}, _} -> picked?(board, name) end),
        else: linked

    silent = for {{name, _domain}, %{failed: why}} when is_binary(why) <- linked, do: {name, why}

    unread =
      for {_key, page} <- linked,
          %{state: "failed"} = there <- page.boards,
          board in [nil, there.slug],
          do: {there.slug, "#{there.machine} could not read its board #{there.name}."}

    Enum.uniq(silent ++ unread)
  end

  defp picked?(board, name), do: String.starts_with?(board, name <> "--")

  # The machine and the board there that an address names. A board here goes first.
  defp linked_board(slug, boards) do
    if Enum.any?(boards, &(&1.slug == slug)), do: nil, else: Tickets.split(slug)
  end

  defp linked(%{machine: _name} = board), do: board
  defp linked(_gone), do: nil

  defp load_linked_detail(socket, {name, board}, id) do
    source = {:linked, name, board, id}

    if source == socket.assigns.source do
      socket
    else
      socket
      |> new_source(source, nil)
      |> assign(detail_state: :loading, unavailable: nil)
      |> ask_linked_ticket()
    end
  end

  defp ask_linked_ticket(%{assigns: %{source: {:linked, name, _, _}}} = socket, which),
    do: if(which.(name), do: ask_linked_ticket(socket), else: socket)

  defp ask_linked_ticket(socket, _which), do: socket

  defp ask_linked_ticket(%{assigns: %{source: {:linked, name, board, id} = source}} = socket) do
    case Enum.find(Tickets.machines(), &(&1.name == name)) do
      nil ->
        linked_ticket(socket, {:ok, nil})

      machine ->
        start_async(socket, :linked_ticket, fn -> {source, Tickets.get(machine, board, id)} end)
    end
  end

  defp ask_linked_ticket(socket), do: socket

  defp ask_missing_ticket(%{assigns: %{detail: nil}} = socket), do: ask_linked_ticket(socket)
  defp ask_missing_ticket(socket), do: socket

  defp linked_ticket(socket, {:ok, nil}), do: assign(socket, detail: nil, detail_state: :missing)

  defp linked_ticket(socket, {:ok, found}) do
    assign(socket,
      detail: Map.delete(found, :url),
      detail_state: :ready,
      github: AsyncResult.ok(found.url)
    )
    |> refresh_worker()
  end

  # What is on the page stays when a later read gets no answer.
  defp linked_ticket(%{assigns: %{detail: nil}} = socket, {:error, why}),
    do: assign(socket, detail_state: :unavailable, unavailable: why)

  defp linked_ticket(socket, {:error, _why}), do: socket

  defp awaiting_registry?(boards),
    do: boards == [] && (Ontic.Env.get(Bw, [])[:boards] || []) != []

  defp warming?(boards), do: Enum.any?(boards, &(&1.state in [:cold, :active_ready]))

  defp options(picked, here, there, field) do
    (picked ++ here ++ Enum.flat_map(there, &Map.fetch!(&1, field)))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp put_cards(socket, cards) do
    previous = socket.assigns.cards

    current =
      cards |> Enum.with_index() |> Map.new(fn {card, index} -> {card.key, {index, card}} end)

    socket =
      Enum.reduce(previous, socket, fn {key, {index, _card}}, socket ->
        case current[key] do
          {^index, _} -> socket
          _ -> stream_delete_by_dom_id(socket, :tickets, "ticket-card-" <> key)
        end
      end)

    cards
    |> Enum.with_index()
    |> Enum.reduce(socket, fn {card, index}, socket ->
      if keep_card(card, previous) == {index, card},
        do: socket,
        else: stream_insert(socket, :tickets, card, at: index)
    end)
    |> assign(:cards, current)
  end

  defp keep_card(card, previous), do: previous[card.key]

  defp load_detail(%{assigns: %{selection: selection}} = socket, boards) do
    linked = selection && linked_board(elem(selection, 0), boards)

    socket =
      if linked,
        do: load_linked_detail(socket, linked, elem(selection, 1)),
        else: load_local_detail(socket, boards)

    socket = refresh_worker(socket)

    case socket.assigns do
      %{live_action: :show, selection: {slug, id}, waiting: waiting} ->
        assign(socket, Shell.nav(__MODULE__, :show, %{"board" => slug, "id" => id}, waiting))

      _ ->
        socket
    end
  end

  defp load_local_detail(socket, boards) do
    {board, ticket, state} = selected(socket.assigns.selection, boards)
    source = ticket && {board.path, ticket}

    socket =
      if source != socket.assigns.source do
        socket
        |> new_source(source, ticket && %{board: board, ticket: ticket})
        |> start_detail_reads()
      else
        update(socket, :detail, fn detail -> detail && %{detail | board: board} end)
      end

    assign(socket, detail_state: state)
  end

  defp new_source(socket, source, detail) do
    socket
    |> cancel_async(:body)
    |> cancel_async(:github)
    |> cancel_async(:history)
    |> cancel_async(:dependencies_found)
    |> assign(
      source: source,
      detail: detail,
      body: nil,
      github: nil,
      history: nil,
      history_open?: false,
      full_description?: false,
      comment_limit: 20
    )
  end

  defp selected(nil, _boards), do: {nil, nil, :none}

  defp selected({slug, id}, boards) do
    with %{path: path} = board <- Enum.find(boards, &(&1.slug == slug)),
         ticket when not is_nil(ticket) <- Store.get_detail(path, id) do
      {board, ticket, :ready}
    else
      nil ->
        board = Enum.find(boards, &(&1.slug == slug))

        state =
          cond do
            board && board.state in [:error, :missing] -> :failed
            board && warming?([board]) -> :loading
            awaiting_registry?(boards) -> :loading
            true -> :missing
          end

        {board, nil, state}
    end
  end

  defp start_detail_reads(%{assigns: %{detail: nil}} = socket), do: socket

  defp start_detail_reads(%{assigns: %{detail: %{board: board, ticket: ticket}}} = socket) do
    if connected?(socket) do
      id = ticket["id"]
      impl = Ontic.Env.get(Bw, [])[:impl] || Bw.CLI
      socket = start_read(socket, :github, fn -> impl.url(board.path, id) end)

      if ticket["body_loaded?"], do: socket, else: body_read(socket, board.path, id)
    else
      socket
    end
  end

  defp body_read(socket, path, id),
    do: start_read(socket, :body, fn -> Bw.show(:owner, path, id, links: false) end)

  defp history_read(socket, %{board: %{path: path}, ticket: %{"id" => id}}),
    do: start_read(socket, :history, fn -> Bw.history(:owner, path, id, limit: 30) end)

  defp history_read(%{assigns: %{source: {:linked, name, board, id}}} = socket, _detail) do
    start_read(socket, :history, fn ->
      with %{} = machine <- Enum.find(Tickets.machines(), &(&1.name == name)),
           {:ok, history} when is_list(history) <- Tickets.history(machine, board, id),
           do: {:ok, history},
           else: (_none -> :error)
    end)
  end

  defp start_read(socket, key, read),
    do: socket |> assign(key, AsyncResult.loading()) |> start_async(key, read)

  defp refresh_worker(%{assigns: %{detail: %{board: board, ticket: ticket}}} = socket),
    do: assign(socket, worker: live_worker(ticket["id"], board))

  defp refresh_worker(socket), do: assign(socket, worker: nil)

  @impl Phoenix.LiveView
  def render(%{live_action: :index} = assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      current_path={@current_path}
      nav_active={@nav_active}
      waiting={@waiting}
    >
      <:toast><.ticket_toasts info={@info_toast} undo={@undo_toast} /></:toast>
      <%!-- On the phone New ticket is the bar's add action and Sync board
           ends the list, so the first ticket sits under the filters. --%>
      <.page width={:work} class="max-desk:flex max-desk:flex-col">
        <.page_head crumbs={@crumbs} title="Tickets">
          <:actions>
            <.button
              id="new-ticket"
              navigate={~p"/tickets/new?#{new_params(@filters, @boards, @linked_boards)}"}
              intent={:primary}
            >
              New ticket
            </.button>
          </:actions>
          <:bar>
            <.icon_button
              id="new-ticket-bar"
              icon="hero-plus"
              label="New ticket"
              navigate={~p"/tickets/new?#{new_params(@filters, @boards, @linked_boards)}"}
            />
          </:bar>
        </.page_head>
        <.board_bar boards={@boards ++ @linked_boards} filters={@filters} />
        <.board_actions
          :if={
            !linked_board(@filters["board"], @boards) ||
              match?(%{syncs?: true}, picked_there(@linked_boards, @filters["board"]))
          }
          boards={@boards ++ syncing(@linked_boards)}
          selected={@filters["board"]}
          write={@write}
          class="max-desk:order-last max-desk:mt-4 max-desk:mb-0"
        />
        <p
          :if={
            why =
              (there = picked_there(@linked_boards, @filters["board"])) && Tickets.no_sync(there)
          }
          id="ticket-board-no-sync"
          class="mb-4 text-body-sm text-graphite max-desk:order-last max-desk:mt-4 max-desk:mb-0"
        >
          {why}
        </p>
        <.ticket_write_failure
          :if={@write_failure && @write_failure.kind in [:sync, :domain]}
          failure={@write_failure}
        />
        <.ticket_filters
          form={@form}
          filters={@filters}
          selection={@selection}
          source={@boards != [] || @linked_boards != []}
          statuses={@status_options}
          sorts={@sort_options}
          types={@type_options}
          labels={@label_options}
        />
        <.board_failure :for={board <- @failures} board={board} />
        <.linked_note :for={{name, text} <- @linked_notes} name={name} text={text} />
        <div class="panel:flex panel:items-start panel:gap-6">
          <div class="min-w-0 flex-1" id="ticket-list">
            <p
              :if={@warming? || @linked_loading?}
              id="tickets-loading"
              role="status"
              class="flex items-center gap-2 py-3 text-graphite"
            >
              <.spinner /> Loading tickets
            </p>
            <.refusal :if={@unknown_board?} id="ticket-board-refused">
              This board is unavailable.
              <.link patch={~p"/tickets"} class="underline">Show all boards</.link>
            </.refusal>
            <.empty_state
              :if={@empty? && !@warming? && !@unknown_board? && @failures == []}
              id="tickets-empty"
              icon="hero-ticket"
            >
              {if @boards == [] && @linked_boards == [],
                do: "No boards yet. A project's Board tab links one, and its tickets show here.",
                else: "No tickets match. Choose another board or clear the filters."}
            </.empty_state>
            <.row_menus id="ticket-menus" rows="#ticket-rows > li">
              <ul
                id="ticket-rows"
                phx-update="stream"
                data-rows
                class="divide-y divide-line border-y border-line [&:not(:has(>*))]:hidden"
              >
                <.ticket_row :for={{dom_id, card} <- @streams.tickets} id={dom_id} card={card} />
              </ul>
            </.row_menus>
            <.ticket_menu :if={@ctx} id="tickets-ctx-menu" ctx={@ctx} close="ctx_close" />
            <div :if={@more? || @closed_hidden > 0} class="flex flex-wrap items-center gap-3 py-4">
              <.button :if={@more?} id="show-more-tickets" phx-click="more-tickets">
                Show more
              </.button>
              <span :if={@closed_hidden > 0} class="text-meta text-graphite">
                {closed_count(@closed_hidden)}
              </span>
              <.button
                :if={@closed_hidden > 0}
                id="show-closed-tickets"
                patch={ticket_index_path(Map.put(@filters, "status", "closed"), @selection)}
                intent={:tertiary}
              >
                Show closed
              </.button>
            </div>
          </div>
          <aside
            :if={@selection}
            id="ticket-panel-host"
            phx-hook=".TicketPanelClose"
            class="panel:sticky panel:top-under-tabs panel:shrink-0"
          >
            <.sheet
              id="ticket-panel"
              desk={:inline}
              detents={[:medium, :large]}
              pad={false}
              keep="#ticket-list, body:has(#ticket-panel-host[data-inline])"
              key={row_selector(@selection)}
              trigger={row_selector(@selection)}
              close={JS.dispatch("ontic:close-ticket-panel", to: "#ticket-panel-host")}
              class="panel:relative! panel:top-auto!"
              aria-label="Ticket"
            >
              <div class="flex min-h-0 flex-col">
                <div class="flex shrink-0 items-start justify-between gap-2 border-b border-line px-4 pb-3 pt-2 desk:pt-4">
                  <h2 class="min-w-0 wrap-anywhere text-title font-semibold">
                    {if(@detail, do: ticket_title(@detail.ticket), else: "Ticket")}
                  </h2>
                  <.icon_button
                    id="close-ticket-panel"
                    icon="hero-x-mark"
                    label="Close ticket panel"
                    patch={ticket_index_path(@filters)}
                    class="shrink-0"
                  />
                </div>
                <div class="min-h-0 overflow-y-auto px-4 pt-4 pb-safe-sheet">
                  <.detail_state state={@detail_state} why={@unavailable} panel />
                  <.editable_detail :if={@detail} {assigns} panel />
                </div>
              </div>
            </.sheet>
          </aside>
          <script :type={Phoenix.LiveView.ColocatedHook} name=".TicketPanelClose">
            export default {
              mounted() {
                const panel = () => this.el.querySelector("#ticket-panel")
                this.syncInline = () => {
                  this.el.toggleAttribute("data-inline", getComputedStyle(this.el).position === "sticky")
                }
                this.syncInline()
                window.addEventListener("resize", this.syncInline)
                let heldHeight
                this.el.addEventListener("gotpointercapture", event => {
                  if (event.target.closest("[data-sheet-grab]")) heldHeight = panel().style.height
                })
                this.el.addEventListener("ontic:close-ticket-panel", () => {
                  // Restore the detent before asking whether to leave a draft.
                  if (heldHeight !== undefined) panel().style.height = heldHeight
                  this.el.querySelector("#close-ticket-panel").click()
                })
                for (const event of ["pointerup", "pointercancel"]) {
                  this.el.addEventListener(event, () => { heldHeight = undefined })
                }
              },
              updated() { this.syncInline() },
              destroyed() { window.removeEventListener("resize", this.syncInline) }
            }
          </script>
        </div>
      </.page>
    </Layouts.app>
    """
  end

  def render(%{live_action: :new} = assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      current_path={@current_path}
      nav_active={@nav_active}
      waiting={@waiting}
    >
      <:toast><.ticket_toasts info={@info_toast} undo={@undo_toast} /></:toast>
      <.page>
        <.page_head crumbs={@crumbs} title="New ticket" show_current_crumb={false} />
        <%= if @partial_create do %>
          <.failure
            id="ticket-partial-create"
            failure={@partial_create.failure}
          >
            The ticket was created. Open it to add the labels.
            <:retry>
              <.button
                id="open-created-ticket"
                navigate={~p"/tickets/#{@partial_create.slug}/#{@partial_create.id}"}
              >
                Open ticket
              </.button>
            </:retry>
          </.failure>
        <% else %>
          <.ticket_write_failure :if={@write_failure} failure={@write_failure} />
          <.create_form
            form={to_form(@create_fields, as: :ticket)}
            boards={@boards ++ Enum.filter(@linked_boards, & &1.changes?)}
            pending={@write != nil}
          />
        <% end %>
      </.page>
    </Layouts.app>
    """
  end

  def render(assigns) do
    ~H"""
    <Layouts.app
      chords={@chords}
      flash={@flash}
      look={@look}
      current_path={@current_path}
      nav_active={@nav_active}
      waiting={@waiting}
    >
      <:toast><.ticket_toasts info={@info_toast} undo={@undo_toast} /></:toast>
      <.page class="wrap-anywhere">
        <.page_head
          crumbs={@crumbs}
          title={if(@detail, do: ticket_title(@detail.ticket), else: "Ticket")}
          show_current_crumb={false}
          ref={@detail && @detail.ticket["id"]}
          object_title
        />
        <.detail_state state={@detail_state} why={@unavailable} />
        <.editable_detail :if={@detail} {assigns} panel={false} />
      </.page>
    </Layouts.app>
    """
  end

  # The picked board stands in the form when a new ticket can go on it.
  defp new_params(filters, boards, linked_boards) do
    if linked_board(filters["board"], boards) &&
         !Enum.any?(linked_boards, &(&1.slug == filters["board"] && &1.changes?)),
       do: %{},
       else: Map.take(filters, ["board"])
  end

  # A linked machine that takes no changes from here.
  defp editable_detail(%{detail: %{board: %{changes?: false}}} = assigns) do
    ~H"""
    <p id="ticket-read-only" class="mb-3 text-meta text-graphite">
      {Tickets.no_changes(@detail.board)}
    </p>
    <.ticket_detail
      boards={@boards}
      focus={@domain_focus}
      detail={@detail}
      body={@body}
      github={@github}
      worker={@worker}
      history={@history}
      history_open?={@history_open?}
      full_description?={@full_description?}
      comment_limit={@comment_limit}
      panel={@panel}
    />
    """
  end

  defp editable_detail(assigns) do
    link_failure? =
      assigns.pick_links? &&
        match?(%{kind: kind} when kind in [:label, :dependency], assigns.write_failure)

    assigns = assign(assigns, :link_failure?, link_failure?)

    ~H"""
    <.ticket_write_failure
      :if={@write_failure && @write_failure.kind not in [:sync, :domain] && !@link_failure?}
      failure={@write_failure}
    />
    <.ticket_editor
      detail={@detail}
      edit={@edit}
      comment={@comment}
      write={@write}
      lifecycle={@lifecycle}
      pick_links?={@pick_links?}
      dependency_query={@dependency_query}
      dependencies_found={@dependencies_found}
      panel={@panel}
    >
      <:link_failure>
        <.ticket_write_failure :if={@link_failure?} failure={@write_failure} />
      </:link_failure>
      <.ticket_detail
        boards={@boards}
        focus={@domain_focus}
        detail={@detail}
        body={@body}
        github={@github}
        worker={@worker}
        history={@history}
        history_open?={@history_open?}
        full_description?={@full_description?}
        comment_limit={@comment_limit}
        panel={@panel}
      />
    </.ticket_editor>
    """
  end

  defp write_error_message(kind) do
    what =
      case kind do
        :sync -> "sync the board"
        :domain -> "change the board domain"
        :create -> "create the ticket"
        :edit -> "save the changes"
        :label -> "update the labels"
        :dependency -> "update the dependencies"
        :comment -> "post the comment"
        :close -> "close the ticket"
        :reopen -> "reopen the ticket"
        :defer -> "defer the ticket"
        :undefer -> "clear the deferral"
        :undo -> "undo the change"
      end

    "Could not #{what}."
  end

  attr :failure, :map, required: true

  defp ticket_write_failure(%{failure: %{refusal: _}} = assigns) do
    ~H"""
    <.refusal id="ticket-write-refused">{@failure.refusal}</.refusal>
    """
  end

  defp ticket_write_failure(assigns) do
    ~H"""
    <.failure id="ticket-write-failure" failure={@failure.details}>
      {@failure.message}
    </.failure>
    """
  end

  attr :info, :map, default: nil
  attr :undo, :map, default: nil

  defp ticket_toasts(assigns) do
    ~H"""
    <.toast
      :if={@undo}
      id="ticket-undo-toast"
      undo="undo-ticket"
      undo_value={%{key: @undo.key}}
      dismiss={JS.push("dismiss-ticket-toast", value: %{key: @undo.key})}
    >
      {@undo.message}
    </.toast>
    <.toast
      :if={@info}
      id="ticket-info-toast"
      dismiss={JS.push("dismiss-ticket-toast", value: %{key: @info.key})}
    >
      {@info.message}
    </.toast>
    """
  end

  defp closed_count(1), do: "1 closed ticket hidden"
  defp closed_count(count), do: "#{count} closed tickets hidden"

  defp row_selector({slug, id}), do: "#ticket-row-" <> ticket_key(slug, id)
end
