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
  objects (`OnticWeb.ObjectComponents`), oldest first. Home's count also brings
  the proposals, failed routines and quota-ended turns that wait, as Home draws
  them. An answer brings the
  next, and the last one closes the dialog. The Shell hook refreshes it when
  what waits changes (`refresh/0`). A decision's choices stand under the card
  it scrolls, so they are in sight however long it is.

  `question_line/1` is the line above an open thread's message field that says
  another agent asked something. Its Answer opens the same dialog on that
  question alone.
  """
  use OnticWeb, :live_component

  import OnticWeb.ObjectComponents,
    only: [home_object: 1, move_card: 1, object: 1, pinned_choices: 1, remote_object: 1]

  alias Ontic.{Agents, Attention, Holds, Schedules, Threads, Workers}
  alias Ontic.Agents.{Icon, Presence}
  alias Ontic.Attention.Row
  alias Ontic.Fleet.{KeptAnswers, Remote}
  alias Ontic.Holds.{About, Hold, Sender, Words}
  alias OnticWeb.Components.{CardChat, ThreadTrustComponents}
  alias OnticWeb.{ObjectComponents, SnoozeMenu}
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadLive.{Home, Thread}
  alias OnticWeb.ThreadMove

  @id "shell-quick-act"

  # What Home's count offers from another machine: the kinds decided
  # with a tap. Home lists the rest.
  @peer_kinds ~w(ask tool_hold cross_domain field_change draft question decision_ask
                 routine_proposal other)a

  # This machine's rows with no hold that Home's count offers too.
  @home_kinds ~w(proposal failed_routine quota)a

  @closed %{
    rows: nil,
    items: [],
    more: 0,
    at: nil,
    names: %{},
    sent: %{},
    done: [],
    details: %{},
    back: nil
  }

  @doc "Reads what waits again, on a page whose dialog is open."
  @spec refresh() :: :ok
  def refresh, do: send_update(__MODULE__, id: @id, refresh: true)

  @doc """
  Takes the items that `OnticWeb.SnoozeMenu` snoozed, by their tokens, out of an open
  dialog, or puts them back. The toast of the snooze says it, so the dialog says nothing.
  """
  @spec snoozed([String.t()], boolean()) :: :ok
  def snoozed(tokens, away?),
    do: send_update(__MODULE__, [{:id, @id}, {if(away?, do: :away, else: :back), tokens}])

  @doc """
  The owner took back the answer to the decision `id`, a hold's id or a linked machine's
  row id. It is offered in the dialog again, and with `open?` the dialog opens on it.
  """
  @spec took_back(String.t(), boolean()) :: :ok
  def took_back(id, open?), do: send_update(__MODULE__, id: @id, took_back: id, open?: open?)

  ## The count

  @doc "The orange count over its place in a row's link, as a button beside that link."
  attr :row, :map, required: true
  attr :dom, :string, required: true, doc: "the id of the row's link"

  def row_count(assigns) do
    ~H"""
    <div
      :if={(@row[:count] || 0) > 0 and @row[:offline] != true}
      class="o-row-count"
      data-digits={@row.count |> Integer.digits() |> length()}
    >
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

  @doc """
  The question another agent asked, above the open thread's message field
  (ontic.web.shell.req.question_line): the newest first, one at a time, with
  Answer, which opens the dialog on it, and Later, which puts away every
  question that waits now on this device. It is a little higher than the row the composer
  keeps for it and takes the rest from the gaps around it, so the thread stands still as a
  question comes or goes.
  """
  attr :questions, :list, required: true, doc: "questions/3's"

  def question_line(assigns) do
    ~H"""
    <div
      :if={@questions != []}
      id="question-line"
      phx-hook=".QuestionLine"
      role="status"
      class="pointer-events-auto -mt-2 -mb-0.5 min-w-0 flex-1 desk:-mt-0.5 desk:mb-0 not-has-[[data-question]:not([hidden])]:hidden offline:hidden"
    >
      <div
        :for={question <- @questions}
        id={"question-line-" <> question.id}
        data-question={question.id}
        hidden
        class="flex min-w-0 items-center gap-1 rounded-lg border border-line bg-raised py-1 pr-1 pl-3 text-meta"
      >
        <p class="flex min-w-0 flex-1 flex-col desk:flex-row desk:gap-2">
          <b class="truncate font-semibold text-ink desk:max-w-2/5 desk:shrink-0">{question.name}</b>
          <span class="min-w-0 truncate text-ink-2">{question.text}</span>
        </p>
        <.button
          type="button"
          size="xs"
          aria-label={"Answer " <> question.name}
          aria-haspopup="dialog"
          phx-click={open_tokens(["item:" <> question.id], "composer-input")}
        >
          Answer
        </.button>
        <.button type="button" size="xs" intent={:tertiary} data-later>Later</.button>
      </div>
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".QuestionLine">
      // The questions put away with Later, by id, on this device.
      const KEY = "ontic:questions-later"
      const KEPT = 200
      const read = () => {
        try { return JSON.parse(localStorage.getItem(KEY)) || [] } catch (_e) { return [] }
      }

      export default {
        mounted() {
          this.el.addEventListener("click", event => {
            // Both buttons lead back to the half-written message. On a phone
            // that would raise the keyboard.
            if (event.target.closest("button") && !document.documentElement.hasAttribute("data-phone-keys"))
              document.getElementById("composer-input")?.focus({preventScroll: true})
            if (!event.target.closest("[data-later]")) return
            const ids = this.lines().map(line => line.dataset.question)
            const later = [...new Set([...read(), ...ids])].slice(-KEPT)
            try { localStorage.setItem(KEY, JSON.stringify(later)) } catch (_e) {}
            for (const line of this.lines()) line.hidden = true
          })
          this.show()
        },
        updated() { this.show() },
        lines() { return [...this.el.querySelectorAll("[data-question]")] },
        show() {
          const later = read()
          const next = this.lines().find(line => !later.includes(line.dataset.question))
          for (const line of this.lines()) {
            // Hidden and shown again by each patch, the line would move the thread off its end.
            this.js().ignoreAttributes(line, ["hidden"])
            line.hidden = line !== next
          }
        },
      }
    </script>
    """
  end

  @doc """
  What `question_line/1` shows in the thread at `path`: the questions of other threads,
  newest first, under every domain focus. One on a machine out of reach cannot be answered,
  so it stays out, and so do those in `shown`, the ids of the items the page already draws.
  """
  @spec questions(Attention.t() | nil, String.t() | nil, [String.t()]) :: [map()]
  def questions(attention, path, shown \\ [])

  def questions(%{rows: rows}, path, shown) do
    asked = Enum.filter(rows, &(&1.kind in [:question, :decision_ask]))
    {peer, local} = Enum.split_with(asked, &(&1.source == :peer))

    peer =
      for %Row{data: %{down: false} = data} = row <- peer,
          data[:reads_only?] != true and data[:unsent?] != true,
          do: question(row, row.id, data.thread)

    local =
      for %Row{data: data} = row <- local,
          path not in [data.path, data.asked_in[:path]],
          do: question(row, data.hold.id, data.asked_in)

    (local ++ peer)
    |> Enum.reject(&(&1.id in shown))
    |> Enum.sort_by(&(&1.at || ~U[1970-01-01 00:00:00Z]), {:desc, DateTime})
  end

  def questions(_none, _path, _shown), do: []

  defp question(%Row{} = row, id, thread) do
    text =
      with %{hold: %Hold{payload: payload} = hold} <- row.data,
           text when is_binary(text) <- payload["question"] || first_question(hold),
           do: text |> About.words(hold) |> OnticWeb.Markdown.plain()

    %{
      id: id,
      at: row.at,
      name: thread[:name] || row.who[:name] || "An agent",
      text: if(is_binary(text), do: text, else: row.title)
    }
  end

  defp first_question(hold),
    do: with([%{"question" => text} | _] <- Holds.questions(hold), do: text)

  @doc "Opens the dialog on what waits in the thread `key`, whose page has `slug`."
  @spec open_thread(Presence.key(), String.t()) :: JS.t()
  def open_thread(key, slug) do
    row =
      case key do
        {:thread, id} -> %{thread_id: id}
        {:worker, ref} -> %{ref: ref}
        _chat -> %{slug: slug}
      end

    JS.push("open", target: "##{id()}", value: %{rows: [token(row)], from: "composer-input"})
  end

  @doc "Opens the dialog on what the `tokens` name (`token/1`), for the button with the DOM id `from`."
  @spec open_tokens([String.t()], String.t()) :: JS.t()
  def open_tokens(tokens, from),
    do: JS.push("open", target: "##{id()}", value: %{rows: tokens, from: from})

  @doc "Opens the dialog on the snoozed row `id`, for the button with the DOM id `from`."
  @spec open_snoozed(String.t(), String.t()) :: JS.t()
  def open_snoozed(id, from),
    do: open_tokens(["snoozed:" <> id], from)

  @doc "What names a row to the dialog, from the row the lists draw."
  @spec token(map()) :: String.t()
  def token(%{page: :home}), do: "home"

  def token(%{instance: name, slug: slug}) when is_binary(name),
    do: "peer:" <> String.replace_prefix(slug, "peer:", "")

  def token(%{ref: ref}) when is_binary(ref), do: "worker:" <> ref
  def token(%{thread_id: id}) when is_binary(id), do: "thread:" <> id
  def token(%{slug: slug}), do: "chat:" <> slug

  ## The dialog

  @impl Phoenix.LiveComponent
  def mount(socket),
    do: {:ok, assign(socket, Map.merge(@closed, %{from: nil, nav_active: nil, chosen: %{}}))}

  @impl Phoenix.LiveComponent
  # A linked machine's card comes back with its next snapshot.
  def update(%{refresh: true}, %{assigns: %{rows: nil, back: id}} = socket) when id != nil,
    do: {:ok, bring_back(socket, id)}

  def update(%{refresh: true}, %{assigns: %{rows: nil}} = socket), do: {:ok, socket}

  def update(%{refresh: true}, %{assigns: %{items: had}} = socket) do
    socket = reload(socket)

    if had != [] and socket.assigns.rows == nil,
      do: Shell.flash(:info, "Nothing left to answer here.")

    {:ok, socket}
  end

  def update(%{took_back: id, open?: open?}, socket) do
    socket = update(socket, :done, &List.delete(&1, id))
    {:ok, if(open?, do: bring_back(socket, id), else: reload(socket))}
  end

  def update(%{away: _tokens}, %{assigns: %{rows: nil}} = socket), do: {:ok, socket}
  def update(%{back: _tokens}, %{assigns: %{rows: nil}} = socket), do: {:ok, socket}

  def update(%{away: tokens}, socket),
    do: {:ok, socket |> update(:done, &(tokens ++ &1)) |> reload()}

  def update(%{back: tokens}, socket),
    do: {:ok, socket |> update(:done, &(&1 -- tokens)) |> reload()}

  def update(assigns, socket), do: {:ok, assign(socket, assigns)}

  # Shows the item the owner took back: in the open dialog, or alone in one that opens for it.
  defp bring_back(socket, id) do
    rows = socket.assigns.rows || ["item:" <> id]
    {items, more} = load(rows)
    items = Enum.reject(items, &(&1.id in socket.assigns.done))

    if Enum.any?(items, &(&1.id == id)) do
      socket
      |> assign(rows: rows, items: items, more: more, at: id, back: nil)
      |> read_detail()
    else
      assign(socket, back: id)
    end
  end

  @impl Phoenix.LiveComponent
  def handle_event("open", %{"rows" => rows, "from" => from} = params, socket)
      when is_list(rows) do
    case load(rows) do
      {[], 0} ->
        Shell.flash(:info, "Nothing waits there now.")
        {:noreply, close(socket)}

      # What waits on Home needs its page, so the count leads there.
      {[], _more} ->
        {:noreply, push_navigate(socket, to: "/")}

      {items, more} ->
        at = (Enum.find(items, &(&1.id == params["at"])) || hd(items)).id
        open = %{@closed | rows: rows, items: items, more: more, at: at}
        {:noreply, socket |> assign(open) |> assign(:from, from) |> read_detail()}
    end
  end

  def handle_event("close", _params, socket), do: {:noreply, close(socket)}

  def handle_event("turn", %{"to" => id}, socket) do
    items = socket.assigns.items

    if Enum.any?(items, &(&1.id == id)),
      do: {:noreply, socket |> assign(at: id) |> read_detail()},
      else: {:noreply, socket}
  end

  def handle_event(noop, _params, socket) when noop in ~w(noop att_noop), do: {:noreply, socket}

  # Everything else acts on the item in view, so a tap that names another
  # one, or an action its card does not offer, writes nothing.
  def handle_event(event, params, socket) do
    item = Enum.find(socket.assigns.items, &(&1.id == socket.assigns.at))

    cond do
      item == nil ->
        {:noreply, socket}

      offered?(event, params, item) ->
        {:noreply, act(event, params, item, socket)}

      true ->
        {:noreply, said(socket, :info, "This changed before your tap. Nothing was sent.")}
    end
  end

  defp offered?(event, params, %{home: %Row{id: id, kind: kind}}),
    do: params["row"] == id and event in home_events(kind)

  defp offered?("decline_move", params, %{move: move}), do: params["id"] == move.item_id

  defp offered?("accept_move", params, %{move: move}) do
    pairs = if move.refusal, do: Enum.map(move.choices, &pair/1), else: [nil]
    params["id"] == move.item_id and params["pair"] in pairs
  end

  defp offered?(event, params, %{row: %Row{} = row}) do
    params["row"] == row.id and
      case event do
        "att_decide" -> "decide" in Remote.offered(row) and option?(row.data.hold, params)
        "att_answer" -> "answer" in Remote.offered(row)
        "att_name" -> true
        "att_remote" -> params["decision"] in Remote.offered(row)
        "att_approve" -> "approve" in Remote.offered(row)
        "att_deny" -> "deny" in Remote.offered(row)
        "att_retry" -> row.kind == :quota
        _other -> false
      end
  end

  defp offered?(event, params, %{entry: %{hold: %Hold{kind: :draft} = hold} = entry}) do
    case event do
      "att_signoff" ->
        params["hold"] == hold.ref and params["digest"] == shown_card(entry)["digest"]

      "att_deny" ->
        params["hold"] == hold.ref

      _other ->
        false
    end
  end

  defp offered?("answer_decision_ask", params, %{
         entry: %{hold: %Hold{kind: :decision_ask} = hold}
       }),
       do: params["id"] == hold.id and option?(hold, params)

  defp offered?(event, params, %{entry: %{hold: %Hold{id: id, kind: kind}}}),
    do: (params["id"] || params["hold"]) == id and event in actions(kind)

  defp offered?(_event, _params, _item), do: false

  defp pair(%{harness: harness, profile: profile}), do: "#{harness}:#{profile}"

  defp option?(%Hold{payload: payload}, params) do
    options = ThreadTrustComponents.normalize_decision_options(payload["options"])

    # With no choice their own words are the answer.
    (params["choice"] == "" and Words.clean(params["note"]) != nil) or
      Enum.any?(options, &(&1.label == params["choice"]))
  end

  defp home_events(:proposal), do: ~w(att_proposal att_settle)
  defp home_events(:failed_routine), do: ~w(att_retry att_deny)
  defp home_events(:quota), do: ~w(att_retry att_ack)

  defp actions(:decision_ask), do: ~w(deny_hold)
  defp actions(:routine_proposal), do: ~w(approve_hold deny_hold)
  defp actions(:question), do: ~w(answer_question dismiss_question)
  defp actions(:ask), do: ~w(allow_once allow_session raise_limit deny)
  defp actions(:cross_domain), do: ~w(allow_once allow_session deny)
  defp actions(:tool), do: ~w(approve allow_session deny)
  defp actions(:field_change), do: ~w(approve deny)
  defp actions(_kind), do: []

  # A Scribe proposal reads its source again first, so no approval holds the page.
  defp act("att_proposal", params, %{home: %Row{id: id, data: %{item: item}}}, socket) do
    domain = if params["domain"] == "work", do: :work, else: :personal

    if socket.assigns.sent[id] == :sending do
      socket
    else
      done = if item.refs["board"], do: "Board added.", else: "Approved."

      socket
      |> put_sent(id, :sending)
      |> start_async({:proposal, id, done}, fn -> Attention.approve_proposal(item.id, domain) end)
    end
  end

  defp act("decline_move", _params, %{move: %{item_id: id}} = item, socket),
    do: moved(socket, item, Threads.Move.decline(id), "The thread stays where it is.")

  defp act("accept_move", params, %{move: move} = item, socket) do
    pick = Enum.find(move.choices, &(pair(&1) == params["pair"]))
    result = Threads.Move.accept(move.item_id, pick && {pick.harness, pick.profile})
    moved(socket, item, result, "Moved into #{move.project.name}.")
  end

  defp act("att_settle", _params, %{home: %Row{data: %{item: item}}}, socket),
    do: signed_off(socket, Attention.skip(item.id), "Skipped.")

  defp act("att_deny", _params, %{home: row}, socket),
    do: signed_off(socket, Attention.ack(row), "Dismissed.")

  defp act("att_ack", _params, %{home: row}, socket),
    do: signed_off(socket, Attention.ack(row), "Marked handled.")

  defp act("att_retry", _params, %{home: %Row{kind: :failed_routine} = row} = item, socket) do
    schedule = row.data.schedule

    case Schedules.run_now(schedule) do
      {:ok, _job} -> peer_done(socket, item.id, "Running #{schedule.name} now.")
      {:error, reason} -> said(socket, :error, Home.message(reason))
    end
  end

  defp act("att_retry", params, %{row: row} = item, socket),
    do: send_peer(socket, item, "retry", pair: params["pair"], slug: row.data.meta[:chat_slug])

  defp act("att_retry", params, %{home: row}, socket) do
    case Home.retry(row, params["pair"]) do
      {:ok, label} -> signed_off(socket, {:ok, row}, "Running it again on #{label}.")
      error -> signed_off(socket, error, nil)
    end
  end

  defp act("att_name", %{"row" => id} = params, _item, socket),
    do: update(socket, :names, &Map.put(&1, id, params["name"] || ""))

  defp act("att_remote", %{"decision" => decision} = params, item, socket),
    do: send_peer(socket, item, decision, ObjectComponents.own_words_opts(item.row, params))

  defp act("att_approve", params, item, socket),
    do: send_peer(socket, item, "approve", ObjectComponents.peer_approval_opts(item.row, params))

  defp act("att_decide", %{"choice" => choice} = params, item, socket) do
    note = Words.clean(params["note"])

    socket
    |> update(:chosen, &Map.put(&1, item.id, Words.kept(choice, note)))
    |> send_peer(item, "decide", choice: choice, note: note)
  end

  defp act("att_answer", params, %{row: %{data: %{hold: hold}}} = item, socket) do
    answers = ObjectComponents.question_answers(hold, params["answers"], params["note"])
    send_peer(socket, item, "answer", answers: answers)
  end

  defp act("att_deny", params, %{row: row} = item, socket),
    do: send_peer(socket, item, "deny", ObjectComponents.own_words_opts(row, params))

  # The card they read goes with the tap, never a newer one: mcpd refuses a
  # digest that is no longer its own. With no card drawn there is no digest.
  # A card that ended leaves the one kept on the hold they read.
  defp act("att_signoff", params, %{entry: %{hold: hold} = entry}, socket) do
    kept = if hold.card_state != :live, do: Sender.rendering(hold)
    card = Map.merge(kept || %{}, shown_card(entry))

    case Attention.approve_draft(hold.ref, Shell.actor(), [card: card] ++ Home.approval(params)) do
      {:ok, decided} -> signed_off(socket, {:ok, hold}, Home.approved(decided))
      error -> signed_off(socket, error, nil)
    end
  end

  defp act("att_deny", params, %{entry: %{hold: hold}}, socket) do
    result = Attention.deny_draft(hold.ref, Shell.actor(), Words.clean(params["note"]))
    signed_off(socket, result, "Denied. Nothing was sent.")
  end

  defp act(
         "answer_decision_ask",
         %{"choice" => choice} = params,
         %{entry: %{hold: hold}},
         socket
       ) do
    note = Words.clean(params["note"])
    done = Shell.decision_flash(Words.kept(choice, note), %{id: hold.id, open: "true"})
    decided(socket, Holds.answer_decision(hold.id, choice, note), done)
  end

  defp act("answer_question", params, %{entry: %{hold: hold}}, socket) do
    answers = ObjectComponents.question_answers(hold, params["answers"], params["note"])
    decided(socket, Holds.answer_question(:owner, hold.id, answers), "Answers sent.")
  end

  defp act(event, params, %{entry: %{hold: %Hold{id: id}}}, socket) do
    {result, done} =
      case event do
        "approve_hold" ->
          {Holds.approve(:owner, id, ObjectComponents.approval_opts(params)),
           ObjectComponents.approval_done(params)}

        "deny_hold" ->
          {Holds.deny(:owner, id, Words.clean(params["note"])), "Dismissed."}

        "dismiss_question" ->
          {Holds.dismiss_question(:owner, id, note: params["note"]), "Dismissed the question."}

        "allow_once" ->
          {Holds.approve(:owner, id, scope: :once, note: params["note"]), "Allowed once."}

        "allow_session" ->
          # Its result says for how long: this session, or the thread.
          {Holds.approve(:owner, id, scope: :session, note: params["note"]), nil}

        "raise_limit" ->
          {Holds.approve(:owner, id, scope: :permanent, note: params["note"]),
           "Allowed and saved the workspace limit."}

        "approve" ->
          {Holds.approve(:owner, id, note: params["note"]), "Approved. It can run once."}

        "deny" ->
          {Holds.deny(:owner, id, params["note"]), "Denied."}
      end

    decided(socket, result, done)
  end

  defp shown_card(%{signoff: %{card: %{} = card}}), do: card
  defp shown_card(_entry), do: %{}

  @impl Phoenix.LiveComponent
  def handle_async({:detail, id}, {:ok, detail}, socket),
    do: {:noreply, update(socket, :details, &Map.put(&1, id, detail))}

  def handle_async({:detail, id}, {:exit, _reason}, socket),
    do: {:noreply, update(socket, :details, &Map.put(&1, id, %{retry: %{allowed: []}}))}

  def handle_async({:proposal, id, done}, result, socket) do
    socket = update(socket, :sent, &Map.delete(&1, id))

    case result do
      {:ok, approved} -> {:noreply, signed_off(socket, approved, done)}
      {:exit, _reason} -> {:noreply, said(socket, :error, "That did not finish. Try again.")}
    end
  end

  def handle_async({:peer, id, name, decision, kind}, result, socket) do
    socket = update(socket, :sent, &Map.delete(&1, id))

    case result do
      {:ok, {:ok, "already"}} ->
        {:noreply, peer_done(socket, id, "Already settled on #{name}. Nothing changed.")}

      {:ok, {:ok, "kept"}} ->
        choice = socket.assigns.chosen[id]
        {:noreply, peer_done(socket, id, Shell.decision_flash(choice, %{row: id, open: "true"}))}

      {:ok, {:ok, {:waits, answer}}} ->
        {:noreply, peer_done(socket, id, ObjectComponents.waits_words(answer))}

      {:ok, {:ok, outcome}} ->
        {:noreply, peer_done(socket, id, Home.remote_text(outcome, decision, kind, name))}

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
        said(socket, :info, done || settled.result)

      {:error, :decided} ->
        said(socket, :error, "Already decided elsewhere. Nothing changed.")

      {:error, :draining} ->
        said(socket, :error, "Ontic is updating. Try again after the update.")

      {:error, :not_live} ->
        said(socket, :error, "The session did not answer in time. Try again.")

      {:error, reason} ->
        said(socket, :error, ObjectComponents.approval_failed(reason))
    end
  end

  # The thread's own page and every rail read it again.
  defp moved(socket, %{key: {:thread, id}}, {:ok, _done}, words) do
    Shell.moved(%{id: id})
    said(socket, :info, words)
  end

  defp moved(socket, _item, {:error, text}, _words), do: said(socket, :error, text)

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
    with %{key: key} <- Enum.find(socket.assigns.items, &(&1.id == id)),
         do: Thread.tell_hold(key, hold)
  end

  defp said(socket, kind, text) do
    Shell.flash(kind, text)
    reload(socket)
  end

  defp send_peer(
         socket,
         %{id: id, row: %Row{kind: kind, data: data} = row},
         decision,
         answer
       ) do
    late? = data.down and not KeptAnswers.keeps?(row, [decision: decision] ++ answer)

    if late? or socket.assigns.sent[id] == :sending do
      socket
    else
      name = Remote.confirm(row, socket.assigns.names[id])
      opts = [decision: decision, confirm: name, digest: data.digest] ++ answer

      socket
      |> put_sent(id, :sending)
      |> start_async({:peer, id, data.instance, decision, kind}, fn ->
        KeptAnswers.answer(row, opts)
      end)
    end
  end

  # The machine's next snapshot, or the routine's run, drops the row; until then
  # it is done here.
  defp peer_done(socket, id, text),
    do: socket |> update(:done, &[id | &1]) |> said(:info, text)

  defp put_sent(socket, id, state), do: update(socket, :sent, &Map.put(&1, id, state))

  defp close(socket), do: assign(socket, @closed)

  # What still waits, on the item in view while it does, else on the one
  # after it. With nothing left the dialog closes.
  defp reload(%{assigns: %{rows: nil}} = socket), do: socket

  defp reload(%{assigns: %{rows: rows, items: had, at: at, done: done}} = socket) do
    {items, more} = load(rows)
    items = Enum.reject(items, &(&1.id in done or snooze_token(&1) in done))
    left = MapSet.new(items, & &1.id)
    {before, from} = Enum.split_while(had, &(&1.id != at))
    next = Enum.find(from ++ before, List.first(items), &(&1.id in left))

    cond do
      items == [] -> close(socket)
      next[:id] == at -> assign(socket, items: items, more: more)
      true -> assign(socket, items: items, more: more, at: next.id)
    end
    |> read_detail()
  end

  # What the item in view draws beside its row, once, off the page's process: which
  # profiles have headroom takes a while.
  defp read_detail(%{assigns: %{items: items, at: at, details: details}} = socket) do
    case Enum.find(items, &(&1.id == at)) do
      %{home: row} when not is_map_key(details, at) ->
        read_detail(socket, at, row)

      %{row: %Row{kind: :quota, data: %{down: false}} = row} when not is_map_key(details, at) ->
        read_detail(socket, at, row)

      _other ->
        socket
    end
  end

  defp read_detail(socket, at, row) do
    socket
    |> assign(:details, Map.put(socket.assigns.details, at, %{}))
    |> start_async({:detail, at}, fn -> Home.detail(row) end)
  end

  ## What waits

  # The rows' items, oldest first, and how many more Home counts that only its page can
  # settle. A thread's row counts nothing that has no card here.
  defp load(["home"]) do
    state = Attention.state(agents: false, typed: false)
    {peer, local} = Enum.split_with(state.rows, &(&1.source == :peer))
    refs = for %Row{data: %{hold: %Hold{ref: ref}}} <- local, into: MapSet.new(), do: ref

    holds = for {_key, hold} = held <- Presence.pending_holds(:all), hold.ref in refs, do: held

    peer =
      for %Row{kind: kind, data: data} = row <- peer,
          kind in @peer_kinds or (kind in @home_kinds and Remote.offered(row) != []),
          do: peer_item(row, data.thread[:path] || Remote.thread_path(data.instance))

    home = for %Row{kind: kind} = row <- local, kind in @home_kinds, do: home_item(row)
    items = hold_items(holds) ++ home ++ peer
    counted = Enum.count(items, &(&1[:row] == nil or Attention.counts?(&1.row)))
    {items, max(state.count - counted, 0)}
  end

  # One question, from the line above the message field: its answer closes the dialog.
  defp load(["item:" <> id]) do
    {items, _more} = load(["home"])
    {Enum.filter(items, &(&1.id == id)), 0}
  end

  # One that is snoozed, from Home's list of them, to read it or to answer it early.
  defp load(["snoozed:" <> id]) do
    state = Attention.state(agents: false, typed: false)

    items =
      case Enum.find(state.snoozed ++ state.rows, &(&1.id == id)) do
        %Row{source: :peer, data: data} = row ->
          [peer_item(row, data.thread[:path] || Remote.thread_path(data.instance))]

        %Row{data: %{hold: %Hold{ref: ref, kind: kind}}} ->
          :all
          |> Presence.pending_holds(Hold.waiting(), [kind])
          |> Enum.filter(fn {_key, hold} -> hold.ref == ref end)
          |> hold_items()

        _gone ->
          []
      end

    {items, 0}
  end

  defp load(tokens) do
    {peer, local} = Enum.split_with(tokens, &String.starts_with?(&1, "peer:"))
    keys = local |> Enum.map(&key/1) |> Enum.reject(&is_nil/1)
    moves = for {:thread, id} <- keys, item <- Threads.Move.open(id), do: move_item(id, item)
    holds = if keys == [], do: [], else: Presence.pending_holds(keys)
    {hold_items(holds) ++ moves ++ Enum.flat_map(peer, &peer_items/1), 0}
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

  defp move_item(thread_id, item) do
    key = {:thread, thread_id}
    record = Threads.get(thread_id)
    refused? = Ontic.Domains.refusal({record.harness, record.profile}) != nil

    pairs =
      if refused?, do: thread_id |> Thread.load() |> Thread.choices() |> elem(0), else: []

    card = Map.put(ThreadMove.view(item.id, record, pairs), :id, "act-move-" <> item.id)
    Map.merge(thread(key), %{id: item.id, key: key, move: card})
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

    %{
      name: agent.name,
      who: agent.name,
      mark: Icon.mark_for(agent),
      path: "/chat/" <> agent.slug
    }
  end

  # The items a peer's row counts (`waiting_ids`), so its count and its cards are one read.
  defp peer_items("peer:" <> key) do
    case Enum.find(Remote.agents(), &(&1.key == key)) do
      nil ->
        []

      %{instance: instance, waiting_ids: ids, path: path} ->
        for %Row{data: %{instance: ^instance, remote_id: id}} = row <- Remote.rows(),
            id in ids,
            do: peer_item(row, path)
    end
  end

  defp home_item(%Row{id: id, who: who} = row),
    do: %{id: id, home: row, name: who[:name] || "Ontic", mark: who[:pick], path: "/"}

  defp peer_item(%Row{} = row, path) do
    name = row.data.thread[:name] || row.who[:name] || row.data.instance
    # Its questions keep the thread, which their Send writes to.
    chat = CardChat.for_row(row)
    row = Remote.in_place(row)
    %{id: row.id, row: row, chat: chat, name: name, mark: row.who[:pick], path: path}
  end

  # Whether the page under the dialog is the one that shows the item, which needs no way there.
  defp here?(%{path: "/"}, :home), do: true

  defp here?(%{path: path}, {:thread, "peer:" <> key}),
    do: Enum.any?(Remote.agents(), &(&1.key == key and &1.path == path))

  defp here?(%{path: path}, {:thread, slug}),
    do: path |> String.split("?") |> hd() == "/chat/" <> slug

  defp here?(_item, _active), do: false

  @impl Phoenix.LiveComponent
  def render(%{rows: nil} = assigns) do
    ~H"""
    <div id={@id} class="contents"></div>
    """
  end

  def render(assigns) do
    %{items: items, at: at, rows: rows} = assigns
    place = Enum.find_index(items, &(&1.id == at))
    item = Enum.at(items, place)

    assigns =
      assign(assigns,
        item: item,
        pinned?: decision?(item),
        place: place,
        total: length(items),
        previous: place > 0 && Enum.at(items, place - 1).id,
        next: place + 1 < length(items) && Enum.at(items, place + 1).id,
        path: if(not here?(item, assigns.nav_active), do: item.path),
        home?: rows == ["home"],
        tokens: items |> Enum.map(&snooze_token/1) |> Enum.reject(&is_nil/1)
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
        data-comeback={
          JS.push("open", target: "#" <> @id, value: %{rows: @rows, from: @from, at: @at})
        }
        class="max-desk:max-h-sheet desk:w-140!"
      >
        <header class="flex shrink-0 items-center gap-2 px-4 pb-3 desk:pt-3">
          <.agent_mark :if={@item.mark} mark={@item.mark} size={24} />
          <h2
            id={@id <> "-title"}
            class="min-w-0 flex-1 truncate text-body leading-body-sm font-semibold text-ink"
          >
            {@item.name}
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
          class="grid min-h-0 min-w-0 flex-1 grid-cols-1 content-start gap-3 overflow-y-auto overscroll-contain px-4 pb-3"
        >
          <.object
            :if={@item[:entry]}
            entry={Map.put(@item.entry, :pinned, @pinned?)}
            chat={CardChat.for_hold(@item.entry.hold, @item.entry[:who])}
            events_to={@myself}
          />
          <.home_object
            :if={@item[:home]}
            row={@item.home}
            within="act-"
            chat={CardChat.for_row(@item.home)}
            detail={@details[@item.id] || %{}}
            down={@sent[@item.id] == :sending}
            now={nil}
            events_to={@myself}
          />
          <.remote_object
            :if={@item[:row]}
            row={@item.row}
            chat={@item.chat}
            within="act-"
            pinned={@pinned?}
            name={@names[@item.id]}
            decision={@sent[@item.id]}
            detail={@details[@item.id] || %{}}
            down={@item.row.data.down}
            keeps
            events_to={@myself}
          />
          <.move_card :if={@item[:move]} entry={@item.move} events_to={@myself} />
          <SnoozeMenu.snooze_button
            :if={length(@tokens) > 1}
            id={@id <> "-snooze-all"}
            tokens={@tokens}
            class="justify-self-end"
          >
            <.icon name={Ontic.Icons.of(:snooze, :mini)} class="size-4" /> Snooze all
          </SnoozeMenu.snooze_button>
          <.more :if={@pinned?} id={@id} more={@more} />
        </div>
        <footer
          :if={@pinned?}
          id={@id <> "-choices"}
          data-own-words
          class="relative flex max-h-sheet-foot shrink-0 flex-col gap-2 overflow-y-auto overscroll-contain border-t border-line px-4 pt-3 pb-safe-sheet desk:pb-3"
        >
          <.pinned_choices
            entry={@item[:entry]}
            row={@item[:row]}
            within="act-"
            decision={@sent[@item.id]}
            down={@item[:row] != nil and @item.row.data.down}
            keeps
            events_to={@myself}
          >
            <.open_link :if={@path} id={@id} path={@path} class="-mr-2" />
          </.pinned_choices>
        </footer>
        <footer
          :if={!@pinned?}
          class="flex shrink-0 items-center justify-between gap-3 px-4 pt-3 pb-safe-sheet desk:pb-3"
        >
          <.more id={@id} more={@more} />
          <.open_link
            :if={@path}
            id={@id}
            path={@path}
            home?={@home? and @item[:home] != nil}
          />
        </footer>
      </.sheet>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :more, :integer, required: true

  defp more(assigns) do
    ~H"""
    <p id={@id <> "-more"} class="min-w-0 text-meta text-graphite">
      <span :if={@more > 0}>{@more} more on Home</span>
    </p>
    """
  end

  attr :id, :string, required: true
  attr :path, :string, required: true
  attr :home?, :boolean, default: false
  attr :class, :string, default: nil

  defp open_link(assigns) do
    ~H"""
    <.button id={@id <> "-open"} size="sm" intent={:tertiary} navigate={@path} class={@class}>
      {if @home?, do: "Open Home", else: "Open thread"}
      <.icon name="hero-arrow-right-mini" class="size-4" />
    </.button>
    """
  end

  defp snooze_token(%{entry: %{hold: hold}}), do: SnoozeMenu.token(hold)
  defp snooze_token(%{row: row}), do: SnoozeMenu.token(row)
  defp snooze_token(_none), do: nil

  defp decision?(%{entry: %{hold: %{kind: kind}}}), do: kind == :decision_ask
  defp decision?(%{home: _row}), do: false
  defp decision?(%{row: row}), do: row.kind == :decision_ask and "decide" in Remote.offered(row)
  defp decision?(_none), do: false
end
