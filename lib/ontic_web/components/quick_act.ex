defmodule OnticWeb.QuickAct do
  @moduledoc """
  The dialog behind the orange count on a thread row
  (ontic.web.shell.req.quick_act): it answers what waits in a thread over
  whatever page the owner is on.

  `row_count/1` draws the count as a button beside a row's link, in the
  rail and on /threads, and `count_button/1` the button alone, on a folded
  group. A tap sends the rows' tokens (`token/1`) to the component every
  page's layout holds, #shell-quick-act. It reads the pending holds those
  rows count (`Ontic.Agents.Presence.pending_holds/1`), or another
  machine's from its snapshot, and draws one at a time with the thread's own
  objects (`OnticWeb.ObjectComponents`), oldest first. An answer brings the
  next, and the last one closes the dialog. The Shell hook refreshes it when
  what waits changes (`refresh/0`).
  """
  use OnticWeb, :live_component

  import OnticWeb.ObjectComponents, only: [object: 1, remote_object: 1]

  alias Ontic.{Agents, Attention, Holds, Threads, Workers}
  alias Ontic.Agents.{Icon, Presence}
  alias Ontic.Attention.Row
  alias Ontic.Fleet.Remote
  alias Ontic.Holds.Hold
  alias Ontic.Mcpd.Poller
  alias OnticWeb.{DomainFocus, ObjectComponents}
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadLive.{Home, Thread}

  @id "shell-quick-act"
  @chief "chief-of-staff"

  # What the chief's count offers from another machine: the kinds decided
  # with a tap. Home lists the rest.
  @peer_kinds ~w(ask tool_hold cross_domain field_change draft)a

  @closed %{rows: nil, items: [], more: 0, at: nil, names: %{}, note: "", sent: %{}, done: []}

  @doc "Reads what waits again, on a page whose dialog is open."
  @spec refresh() :: :ok
  def refresh, do: send_update(__MODULE__, id: @id, refresh: true)

  ## The count

  @doc "The orange count over its place in a row's link, as a button beside that link."
  attr :row, :map, required: true
  attr :dom, :string, required: true, doc: "the id of the row's link"

  def row_count(assigns) do
    ~H"""
    <div :if={(@row[:count] || 0) > 0 and @row[:offline] != true} class="o-row-count">
      <.count_button id={"act-" <> @dom} rows={[@row]} count={@row.count} name={@row.label} />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :rows, :list, required: true, doc: "the rows whose counts it sums"
  attr :count, :integer, required: true
  attr :name, :string, required: true

  def count_button(assigns) do
    words = "Act on #{assigns.count} waiting #{if assigns.count == 1, do: "item", else: "items"}"
    assigns = assign(assigns, words: words, tokens: Enum.map(assigns.rows, &token/1))

    ~H"""
    <button
      id={@id}
      type="button"
      title={@words}
      aria-label={"#{@words}: #{@name}"}
      aria-haspopup="dialog"
      phx-click={JS.push("open", target: "##{id()}", value: %{rows: @tokens, from: @id})}
      class="relative inline-grid h-5 min-w-5 shrink-0 cursor-pointer place-items-center rounded-md bg-turn px-1.5 text-caption leading-flat font-bold text-on-turn tabular-nums transition-transform duration-(--o-dur-fast) after:absolute after:-inset-1 hover:scale-110 hover:ring-2 hover:ring-turn-ink focus-visible:scale-110 max-desk:after:-inset-3"
    >
      {@count}
    </button>
    """
  end

  defp id, do: @id

  @doc "What names a row to the dialog, from the row the lists draw."
  @spec token(map()) :: String.t()
  def token(%{slug: "home"}), do: "home"

  def token(%{instance: name, slug: slug}) when is_binary(name),
    do: "peer:" <> String.replace_prefix(slug, "peer:", "")

  def token(%{ref: ref}) when is_binary(ref), do: "worker:" <> ref
  def token(%{thread_id: id}) when is_binary(id), do: "thread:" <> id
  def token(%{slug: slug}), do: "chat:" <> slug

  ## The dialog

  @impl Phoenix.LiveComponent
  def mount(socket), do: {:ok, assign(socket, Map.put(@closed, :from, nil))}

  @impl Phoenix.LiveComponent
  def update(%{refresh: true}, %{assigns: %{rows: nil}} = socket), do: {:ok, socket}

  def update(%{refresh: true}, %{assigns: %{items: had}} = socket) do
    socket = reload(socket)

    if had != [] and socket.assigns.rows == nil,
      do: Shell.flash(:info, "Nothing left to answer here.")

    {:ok, socket}
  end

  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  @impl Phoenix.LiveComponent
  def handle_event("open", %{"rows" => rows, "from" => from}, socket) when is_list(rows) do
    {items, more} = load(rows)
    at = List.first(items)[:id]
    open = %{@closed | rows: rows, items: items, more: more, at: at}
    {:noreply, socket |> assign(open) |> assign(:from, from)}
  end

  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  def handle_event("turn", %{"to" => id}, socket) do
    if Enum.any?(socket.assigns.items, &(&1.id == id)),
      do: {:noreply, assign(socket, at: id, note: "")},
      else: {:noreply, socket}
  end

  def handle_event("note", %{"note" => note}, socket), do: {:noreply, assign(socket, :note, note)}
  def handle_event(noop, _params, socket) when noop in ~w(noop att_noop), do: {:noreply, socket}

  def handle_event("att_name", %{"row" => id} = params, socket),
    do: {:noreply, update(socket, :names, &Map.put(&1, id, params["name"] || ""))}

  def handle_event("answer_decision_ask", %{"id" => id, "choice" => choice}, socket) do
    result = Holds.answer_decision(id, choice, socket.assigns.note)
    {:noreply, decided(socket, result, "Decision recorded: #{choice}.")}
  end

  def handle_event("approve_hold", %{"id" => id} = params, socket) do
    result = Holds.approve(:owner, id, ObjectComponents.approval_opts(params))
    {:noreply, decided(socket, result, ObjectComponents.approval_done(params))}
  end

  def handle_event("deny_hold", %{"id" => id}, socket),
    do: {:noreply, decided(socket, Holds.deny(:owner, id), "Dismissed.")}

  def handle_event("answer_question", %{"hold" => id} = params, socket) do
    result =
      case Holds.get(id) do
        %Hold{kind: :question} = hold ->
          answers = ObjectComponents.question_answers(hold, params["answers"])
          Holds.answer_question(:owner, hold, answers)

        _gone ->
          {:error, :decided}
      end

    {:noreply, decided(socket, result, "Answers sent.")}
  end

  def handle_event("dismiss_question", %{"hold" => id}, socket) do
    result = Holds.dismiss_question(:owner, id)
    {:noreply, decided(socket, result, "Dismissed the question.")}
  end

  def handle_event("att_signoff", %{"hold" => ref} = params, socket) do
    name = socket.assigns.names[params["row"]]
    result = Attention.approve_draft(ref, Shell.actor(), Poller.card_for(ref), name)
    {:noreply, signed_off(socket, result, "Approved.")}
  end

  def handle_event("att_deny", %{"hold" => ref}, socket) do
    result = Attention.deny_draft(ref, Shell.actor())
    {:noreply, signed_off(socket, result, "Denied. Nothing was sent.")}
  end

  def handle_event("att_remote", %{"row" => id, "decision" => decision}, socket),
    do: {:noreply, send_peer(socket, id, decision)}

  def handle_event("att_approve", %{"row" => id}, socket),
    do: {:noreply, send_peer(socket, id, "approve")}

  def handle_event("att_deny", %{"row" => id}, socket),
    do: {:noreply, send_peer(socket, id, "deny")}

  def handle_event(decision, %{"hold" => id}, socket) do
    case decision do
      "allow_once" ->
        {:noreply, decided(socket, Holds.approve(:owner, id, scope: :once), "Allowed once.")}

      "allow_session" ->
        result = Holds.approve(:owner, id, scope: :session)
        {:noreply, decided(socket, result, "Allowed for this session.")}

      "raise_limit" ->
        result = Holds.approve(:owner, id, scope: :permanent)
        {:noreply, decided(socket, result, "Allowed and saved the workspace limit.")}

      "approve" ->
        {:noreply, decided(socket, Holds.approve(:owner, id), "Approved. It can run once.")}

      "deny" ->
        {:noreply, decided(socket, Holds.deny(:owner, id), "Denied.")}
    end
  end

  @impl Phoenix.LiveComponent
  def handle_async({:peer, id, name, decision}, result, socket) do
    socket = update(socket, :sent, &Map.delete(&1, id))

    case result do
      {:ok, {:ok, "already"}} ->
        {:noreply, peer_done(socket, id, "Already settled on #{name}. Nothing changed.")}

      {:ok, {:ok, _decided}} ->
        {:noreply, peer_done(socket, id, Home.remote_text(decision, name))}

      {:ok, {:error, gone}} when gone in [:gone, :not_found] ->
        {:noreply, peer_done(socket, id, "Already settled on #{name}. Nothing changed.")}

      {:ok, {:error, reason}} ->
        {:noreply, put_sent(socket, id, Home.remote_refusal(reason, decision, name))}

      {:exit, _reason} ->
        {:noreply, put_sent(socket, id, Home.remote_refusal(:timeout, decision, name))}
    end
  end

  ## Answers

  defp decided(socket, result, done) do
    case result do
      {:ok, settled} ->
        tell_thread(socket, settled)
        said(socket, :info, done)

      {:error, :decided} ->
        said(socket, :info, "Already decided elsewhere. Nothing changed.")

      {:error, :draining} ->
        said(socket, :error, "Ontic is updating. Try again after the update.")

      {:error, :not_live} ->
        said(socket, :error, "The session did not answer in time. Try again.")

      {:error, :runtime_override} ->
        text = "A runtime override fixes this limit. Allow once or for this session."
        said(socket, :error, text)

      {:error, reason} ->
        said(socket, :error, ObjectComponents.approval_failed(reason))
    end
  end

  defp signed_off(socket, {:ok, _hold}, done) do
    Attention.broadcast()
    said(socket, :info, done)
  end

  defp signed_off(socket, {:error, reason}, _done),
    do: said(socket, :error, Home.message(reason))

  # The thread's own page, open under the dialog or in another tab, draws
  # the hold settled.
  defp tell_thread(socket, %{hold: %Hold{} = hold}), do: tell_thread(socket, hold)

  defp tell_thread(socket, %Hold{id: id} = hold) do
    with %{key: key} <- Enum.find(socket.assigns.items, &(&1.id == id)) do
      topic = Thread.topic(%Thread{key: key})
      Phoenix.PubSub.broadcast(Ontic.PubSub, topic, {:thread, topic, {:hold, hold}})
    end
  end

  defp said(socket, kind, text) do
    Shell.flash(kind, text)
    reload(socket)
  end

  defp send_peer(socket, id, decision) do
    item = Enum.find(socket.assigns.items, &(&1.id == id))

    if item == nil or socket.assigns.sent[id] == :sending do
      socket
    else
      %Row{kind: kind, data: data} = item.row
      opts = [decision: decision, confirm: socket.assigns.names[id], digest: data.digest]
      target = {kind, data.remote_id}

      socket
      |> put_sent(id, :sending)
      |> start_async({:peer, id, data.instance, decision}, fn ->
        Remote.decide_approval(data.instance, target, opts)
      end)
    end
  end

  # The machine's next snapshot drops the row; until then it is done here.
  defp peer_done(socket, id, text),
    do: socket |> update(:done, &[id | &1]) |> said(:info, text)

  defp put_sent(socket, id, state), do: update(socket, :sent, &Map.put(&1, id, state))

  defp close(socket), do: assign(socket, @closed)

  # What still waits, on the item in view while it does, else on the one
  # after it. With nothing left the dialog closes.
  defp reload(%{assigns: %{rows: nil}} = socket), do: socket

  defp reload(%{assigns: %{rows: rows, items: had, at: at, done: done}} = socket) do
    {items, more} = load(rows)
    items = Enum.reject(items, &(&1.id in done))
    left = MapSet.new(items, & &1.id)
    {before, from} = Enum.split_while(had, &(&1.id != at))
    next = Enum.find(from ++ before, List.first(items), &(&1.id in left))

    cond do
      items == [] and had != [] -> close(socket)
      next[:id] == at -> assign(socket, items: items, more: more)
      true -> assign(socket, items: items, more: more, at: next.id, note: "")
    end
  end

  ## What waits

  # The rows' items, oldest first, and how many things they count that only
  # their own page can settle.
  defp load(["home"]) do
    state = Attention.state()
    focus = DomainFocus.get()
    {peer, local} = Enum.split_with(state.rows, &(&1.source == :peer))
    hidden = DomainFocus.hidden_rows(local, focus)

    refs =
      for %Row{id: id, data: %{hold: %Hold{ref: ref}}} <- local,
          id not in hidden,
          into: MapSet.new(),
          do: ref

    holds = for {_key, hold} = held <- Presence.pending_holds(:all), hold.ref in refs, do: held

    peer =
      for %Row{kind: kind, data: data} = row <- peer,
          kind in @peer_kinds and Remote.in_focus?(data.domain, focus),
          do: peer_item(row, Remote.thread_path(data.instance))

    items = hold_items(holds) ++ peer
    {items, max(Shell.waiting(state, focus) - length(items), 0)}
  end

  defp load(tokens) do
    {peer, local} = Enum.split_with(tokens, &String.starts_with?(&1, "peer:"))
    keys = local |> Enum.map(&key/1) |> Enum.reject(&is_nil/1)
    moves = for {:thread, id} <- keys, do: length(Threads.Move.open(id))
    holds = if keys == [], do: [], else: Presence.pending_holds(keys)
    {items, more} = peer |> Enum.map(&peer_items/1) |> Enum.unzip()
    {hold_items(holds) ++ Enum.concat(items), Enum.sum(moves) + Enum.sum(more)}
  end

  defp key("worker:" <> ref), do: {:worker, ref}
  defp key("thread:" <> id), do: {:thread, id}

  defp key("chat:" <> slug) do
    case Agents.get(slug) do
      %{id: id} -> {:chat, id}
      nil -> nil
    end
  end

  defp key(_token), do: nil

  defp hold_items(holds) do
    threads = holds |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Map.new(&{&1, thread(&1)})

    for {key, hold} <- holds do
      thread = threads[key]

      Map.merge(thread, %{
        id: hold.id,
        key: key,
        entry: entry(hold, thread),
        path: at_hold(thread, hold)
      })
    end
  end

  defp entry(hold, thread) do
    type = if hold.kind in [:ask, :question], do: hold.kind, else: :hold
    entry = %{type: type, hold: hold, prefix: "act-", who: thread.who}

    if hold.kind == :draft,
      do: hd(ObjectComponents.prepare_signoffs([entry], nil)),
      else: entry
  end

  defp at_hold(%{path: path}, hold), do: path <> "?" <> URI.encode_query(item: hold.ref)

  defp thread({:worker, ref}) do
    worker = Workers.get(ref)

    %{
      name: (worker && worker.title) || ref,
      who: Workers.subject(ref),
      mark: Icon.mark_for(worker || {:worker, ref}),
      path: "/chat/" <> ref
    }
  end

  defp thread({:thread, id}) do
    thread = Threads.get(id)
    agent = Agents.get(thread.agent_id)

    %{
      name: Threads.label(thread, agent.name),
      who: agent.name,
      mark: Icon.mark_for(agent),
      path: "/chat/" <> id
    }
  end

  defp thread({:chat, id}) do
    agent = Agents.get(id)
    path = if agent.slug == @chief, do: "/", else: "/chat/" <> agent.slug
    %{name: agent.name, who: agent.name, mark: Icon.mark_for(agent), path: path}
  end

  # The items a peer's row counts are the ones its snapshot names its agent on.
  defp peer_items("peer:" <> key) do
    case Enum.find(Remote.agents(), &(&1.key == key)) do
      nil ->
        {[], 0}

      agent ->
        items =
          for %Row{who: %{name: name}, data: %{instance: instance}} = row <- Remote.rows(),
              instance == agent.instance and name == agent.name,
              do: peer_item(row, agent.path)

        {items, max(agent.waiting - length(items), 0)}
    end
  end

  defp peer_item(%Row{} = row, path) do
    name = row.who[:name] || row.data.instance
    %{id: row.id, row: row, name: name, mark: row.who[:pick], path: path}
  end

  # Where Open thread goes with no item to show: the first row's own page.
  defp jump(["home" | _]), do: "/"

  defp jump(["peer:" <> key | _]) do
    case Enum.find(Remote.agents(), &(&1.key == key)) do
      nil -> "/instances"
      agent -> agent.path
    end
  end

  defp jump([token | _]) do
    case key(token) do
      nil -> "/threads"
      key -> thread(key).path
    end
  end

  @impl Phoenix.LiveComponent
  def render(%{rows: nil} = assigns) do
    ~H"""
    <div id={@id} class="contents"></div>
    """
  end

  def render(assigns) do
    %{items: items, at: at, rows: rows} = assigns
    place = Enum.find_index(items, &(&1.id == at))
    item = place && Enum.at(items, place)

    assigns =
      assign(assigns,
        item: item,
        place: place,
        total: length(items),
        previous: place && place > 0 && Enum.at(items, place - 1).id,
        next: place && place + 1 < length(items) && Enum.at(items, place + 1).id,
        path: if(item, do: item.path, else: jump(rows)),
        home?: rows == ["home"]
      )

    ~H"""
    <div id={@id} class="contents">
      <.sheet
        id={@id <> "-sheet"}
        desk={:dialog}
        width={:panel}
        pad={false}
        trigger={~s([id="#{@from}"])}
        role="dialog"
        aria-modal="true"
        aria-labelledby={@id <> "-title"}
        close={JS.push("close", target: @myself)}
        class="max-desk:max-h-11/12 desk:w-140!"
      >
        <header class="flex shrink-0 items-center gap-2 px-4 pb-3 desk:pt-3">
          <.agent_mark :if={@item && @item.mark} mark={@item.mark} size={24} />
          <h2
            id={@id <> "-title"}
            class="min-w-0 flex-1 truncate text-body leading-body-sm font-semibold text-ink"
          >
            {if @item, do: @item.name, else: Presence.word(:waiting)}
          </h2>
          <span :if={@total > 1} class="flex shrink-0 items-center">
            <.icon_button
              id={@id <> "-before"}
              icon="hero-chevron-left-mini"
              label="Previous item"
              size="sm"
              disabled={!@previous}
              phx-click="turn"
              phx-value-to={@previous}
              phx-target={@myself}
            />
            <span id={@id <> "-place"} class="text-meta text-graphite tabular-nums">
              {@place + 1} of {@total}
            </span>
            <.icon_button
              id={@id <> "-after"}
              icon="hero-chevron-right-mini"
              label="Next item"
              size="sm"
              disabled={!@next}
              phx-click="turn"
              phx-value-to={@next}
              phx-target={@myself}
            />
          </span>
          <.icon_button
            id={@id <> "-close"}
            icon="hero-x-mark"
            label="Close"
            phx-click="close"
            phx-target={@myself}
            class="-mr-2"
          />
        </header>
        <div
          id={@id <> "-body"}
          class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-3 overflow-y-auto overscroll-contain px-4"
        >
          <.object
            :if={@item[:entry]}
            entry={Map.put(@item.entry, :name, @names[draft_row(@item.entry)])}
            events_to={@myself}
          />
          <.remote_object
            :if={@item[:row]}
            row={@item.row}
            within="act-"
            name={@names[@item.id]}
            decision={@sent[@item.id]}
            down={@item.row.data.down}
            events_to={@myself}
          />
          <.form
            :if={match?(%{entry: %{hold: %{kind: :decision_ask}}}, @item)}
            for={%{}}
            id={@id <> "-note-form"}
            phx-change="note"
            phx-submit="noop"
            phx-target={@myself}
          >
            <.input
              id={@id <> "-note"}
              name="note"
              value={@note}
              label="Note to send with your choice (optional)"
              autocomplete="off"
              phx-debounce="200"
            />
          </.form>
          <p :if={!@item} id={@id <> "-elsewhere"} class="text-body-sm text-ink-2">
            {if @home?, do: "Home lists what waits.", else: "Its thread shows what waits."}
          </p>
        </div>
        <footer class="flex shrink-0 items-center justify-between gap-3 px-4 pt-3 pb-safe-sheet desk:pb-3">
          <p id={@id <> "-more"} class="min-w-0 text-meta text-graphite">
            <span :if={@item && @more > 0}>
              {@more} more {if @home?, do: "on Home", else: "in the thread"}
            </span>
          </p>
          <.button id={@id <> "-open"} size="sm" intent={:tertiary} navigate={@path}>
            {if @item || !@home?, do: "Open thread", else: "Open Home"}
            <.icon name="hero-arrow-right-mini" class="size-4" />
          </.button>
        </footer>
      </.sheet>
    </div>
    """
  end

  defp draft_row(%{hold: hold}), do: Row.dom_id(["hold", hold.ref])
end
