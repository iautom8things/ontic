defmodule OnticWeb.RailTriage do
  @moduledoc """
  The one-click actions on a thread row (ontic.web.shell.req.row_triage),
  which the rail and /threads share: Dismiss and Retry on a stuck one, and
  Bring back or Wake on a row that was put away. Any other row has none. Its
  menu holds Settle and Snooze, and only an opened thread or worker stops.

  `quick/1` draws Pin, Snooze and Archive over the end of a sidebar row while the pointer
  is on it or the keyboard is in it (ontic.web.shell.req.row_quick). They do what the row's
  menu does, through `OnticWeb.RailMenu`.

  `actions/1` draws the buttons beside a row's link, always, in room the link
  keeps for them (`.o-triage-row` in app.css), so a row never moves under the
  pointer. Each sends `triage` with `do`, `slug` and, for a row on another
  machine, `instance`.

  `run/3` does the work and answers the toast to put up.
  """
  use OnticWeb, :html

  import Phoenix.LiveView, only: [put_private: 3, start_async: 3]

  alias Ontic.{Agents, Attention, Threads, Workers}
  alias Ontic.Agents.Agent
  alias Ontic.Fleet.Store
  alias Ontic.Threads.Thread
  alias Ontic.Workers.Worker
  alias OnticWeb.Live.Shell
  alias OnticWeb.ThreadLive.Act
  alias OnticWeb.{LinkedRows, RailSelect, WorkerCards}

  @type action :: :settle | :dismiss | :retry | :unsettle | :wake
  @typedoc "The action, the row's slug, its machine when not this one, and the session a Retry was drawn for."
  @type asked :: {action(), String.t(), String.t() | nil, String.t() | nil}
  @type toast :: {:info | :error, String.t() | map()}

  @verbs ~w(settle dismiss retry unsettle wake)

  @doc "What a row offers, from its presence, its kind and where it runs."
  @spec for_row(map()) :: [action()]
  def for_row(%{offline: true}), do: []

  def for_row(row) do
    name = row[:instance]
    if is_binary(name) and Store.reads_only?(name), do: [], else: acts(row)
  end

  defp acts(%{tuck: :snoozed}), do: [:wake]
  defp acts(%{tuck: :settled}), do: [:unsettle]

  defp acts(%{ref: ref, presence: :stuck} = row) when is_binary(ref),
    do: if(row[:dismiss?] == false, do: [:retry], else: [:dismiss, :retry])

  # A chat there takes both or neither.
  defp acts(%{instance: name, ref: nil, presence: :stuck} = row) when is_binary(name),
    do: if(row[:dismiss?] == true, do: [:dismiss, :retry], else: [])

  defp acts(%{presence: :stuck}), do: [:dismiss, :retry]
  defp acts(_row), do: []

  attr :row, :map, required: true
  attr :dom, :string, required: true, doc: "the id of the row's link"
  attr :target, :any, default: nil

  def actions(assigns) do
    assigns = assign(assigns, actions: for_row(assigns.row))

    ~H"""
    <div
      :if={@actions != []}
      class="o-row-actions"
      data-count={length(@actions)}
      data-stuck={@row[:presence] == :stuck and is_nil(@row[:tuck])}
    >
      <.icon_button
        :for={action <- @actions}
        id={"#{@dom}-#{action}"}
        icon={icon_of(action)}
        label={label(action, @row)}
        title={word(action)}
        size="sm"
        class="desk:size-7 desk:rounded-sm"
        phx-click={send_to(action, @row, @target)}
      />
    </div>
    """
  end

  @doc """
  What a row offers under the pointer. One with buttons of its own offers nothing more, and
  Snooze and Archive only stand where Select mode could put the row away.
  """
  @spec quick_for(map()) :: [:pin | :unpin | :snooze | :archive]
  def quick_for(%{offline: true}), do: []

  def quick_for(row) do
    if for_row(row) == [] and pins?(row) do
      rests? = RailSelect.why_not(row) == nil

      [if(row[:pinned?], do: :unpin, else: :pin)] ++
        if(rests?, do: [:snooze], else: []) ++
        if(rests? and thread?(row), do: [:archive], else: [])
    else
      []
    end
  end

  @doc """
  What a phone thread row offers on horizontal swipe (`assets/js/row_swipe.js`):
  right swipe reveals Pin/Unpin and Snooze (or Bring back / Wake on tucked rows),
  left swipe reveals Snooze and Archive (or Dismiss on a stuck local worker row).
  """
  @spec swipe_actions(map()) :: %{right: [atom()], left: [atom()]}
  def swipe_actions(%{offline: true}), do: %{right: [], left: []}

  def swipe_actions(row) do
    name = row[:instance]

    if is_binary(name) and Store.reads_only?(name) do
      %{right: [], left: []}
    else
      tuck = row[:tuck]
      pin_act = if pins?(row), do: [if(row[:pinned?], do: :unpin, else: :pin)], else: []
      rests? = RailSelect.why_not(row) == nil
      remote_worker? = is_binary(name) and is_binary(row[:ref])
      stuck_dismiss? = not remote_worker? and :dismiss in for_row(row)

      right =
        case tuck do
          :snoozed -> [:wake]
          :settled -> [:unsettle]
          _ -> pin_act ++ if(rests?, do: [:snooze], else: [])
        end

      left =
        cond do
          tuck != nil ->
            []

          stuck_dismiss? ->
            [:dismiss]

          rests? ->
            [:snooze] ++ if(thread?(row), do: [:archive], else: [])

          true ->
            []
        end

      %{right: right, left: left}
    end
  end

  # Plain has no chat of its own to pin, only threads.
  defp pins?(%{instance: name} = row) when is_binary(name), do: row[:pins?] == true
  defp pins?(row), do: row.slug != "plain"

  # An agent's own chat has no archive here.
  defp thread?(%{instance: name} = row) when is_binary(name), do: row[:thread?] == true
  defp thread?(row), do: match?("thread:" <> _id, row[:key])

  attr :row, :map, required: true
  attr :dom, :string, required: true, doc: "the id of the row's link"

  @doc """
  The place of a row's buttons. It only says what the row offers: the browser puts the buttons
  of `quick_set/1` there, so a row does not send them each time it is drawn.
  """
  def quick(assigns) do
    assigns = assign(assigns, offers: Enum.join(quick_for(assigns.row), " "))

    ~H"""
    <div
      :if={@offers != ""}
      id={"quick-" <> @dom}
      class="o-row-quick"
      phx-update="ignore"
      data-offers={@offers}
      data-waits={(@row[:count] || 0) > 0}
    >
    </div>
    """
  end

  @doc """
  The buttons that rows offer (`quick/1`), once for the sidebar. The hook copies them into a
  row when the pointer or focus first comes to it, and again when the row offers something else.
  """
  def quick_set(assigns) do
    ~H"""
    <div id="rail-quick" phx-hook=".RowQuick" phx-update="ignore" hidden>
      <.icon_button
        :for={{action, icon, word, opens} <- quick_buttons()}
        data-quick={action}
        icon={icon}
        label={word}
        title={word}
        size="xs"
        aria-haspopup={opens}
        data-menu-page={action == :snooze && "snooze"}
      />
    </div>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".RowQuick">
      import {pushAside} from "@/js/push_aside.js"
      export default {
        mounted() {
          const rail = this.el.closest("#rail")
          const drawn = new WeakMap()
          const fill = slot => {
            const row = slot.parentElement.querySelector(":scope > a")
            const words = row.querySelector("[data-name]")?.cloneNode(true)
            words?.querySelectorAll(".o-name-mark, .o-name-end").forEach(mark => mark.remove())
            const name = (words || row).textContent.replace(/\s+/g, " ").trim()
            const {offers} = slot.dataset
            const now = offers + " " + name
            if (drawn.get(slot) === now && slot.childElementCount) return
            drawn.set(slot, now)
            const had = [...slot.children].indexOf(document.activeElement)
            const buttons = offers.split(" ").map(act => {
              const button = this.el.querySelector(`[data-quick="${act}"]`).cloneNode(true)
              button.id = `quick-${act}-${row.id}`
              button.setAttribute("aria-label", `${button.title}: ${name}`)
              // The row's menu listens for this one (Surfaces.row_menus/1).
              if (act === "snooze") button.dataset.rowMenu = row.id
              return button
            })
            slot.replaceChildren(...buttons)
            if (had >= 0) (buttons[had] || row).focus({preventScroll: true})
          }
          const come = e => {
            const slot = e.target.closest?.(".o-triage-row")?.querySelector(":scope > .o-row-quick")
            if (slot) fill(slot)
          }
          rail.addEventListener("pointerover", come)
          rail.addEventListener("focusin", come)
          rail.addEventListener("click", e => {
            const button = e.target.closest?.(".o-row-quick > [data-quick]")
            if (!button || button.dataset.rowMenu) return
            const row = button.closest(".o-triage-row").querySelector(":scope > a")
            pushAside("ctx_row", {row: row.id, do: button.dataset.quick}, this.el)
          })
          // What a row offers can change under the pointer.
          this.seen = new MutationObserver(changes => {
            for (const {target} of changes) if (target.childElementCount && target.dataset.offers) fill(target)
          })
          this.seen.observe(rail, {subtree: true, attributeFilter: ["data-offers"]})
        },
        destroyed() { this.seen.disconnect() },
      }
    </script>
    """
  end

  defp quick_buttons,
    do: [
      {:pin, Ontic.Icons.of(:pin), "Pin to top", nil},
      {:unpin, Ontic.Icons.of(:unpin), "Unpin", nil},
      {:snooze, Ontic.Icons.of(:snooze), "Snooze", "menu"},
      {:archive, "hero-archive-box-micro", "Archive", "dialog"}
    ]

  defp send_to(action, row, target) do
    value = %{
      do: action,
      slug: if(row[:instance], do: row[:there] || row.ref, else: row.slug),
      instance: row[:instance]
    }

    # The crash this row shows, so a Retry never runs after a later one.
    value = if action == :retry, do: Map.put(value, :session, row[:stuck_session]), else: value

    push = if target, do: [value: value, target: target], else: [value: value]
    JS.push("triage", push)
  end

  defp icon_of(:dismiss), do: "hero-x-mark-mini"
  defp icon_of(:retry), do: "hero-arrow-path-mini"
  defp icon_of(:unsettle), do: "hero-arrow-uturn-left-mini"
  defp icon_of(:wake), do: Ontic.Icons.of(:wake_now, :mini)

  defp word(:dismiss), do: "Dismiss"
  defp word(:retry), do: "Retry"
  defp word(:unsettle), do: "Bring back"
  defp word(:wake), do: "Wake now"

  defp label(action, row), do: "#{word(action)}: #{row.label}"

  @doc "The action a `triage` event names, or nil for one no button sends."
  @spec parse(map()) :: asked() | nil
  def parse(%{"do" => verb, "slug" => slug} = params) when verb in @verbs and is_binary(slug),
    do: {String.to_existing_atom(verb), slug, params["instance"], params["session"]}

  def parse(_params), do: nil

  @doc "Whether an action starts a session or calls another machine, so it runs off the page's process."
  @spec slow?(asked()) :: boolean()
  def slow?({action, _slug, instance, _session}), do: action == :retry or instance != nil

  @doc """
  Handles a `triage` event for the rail or a page: a quick action runs at
  once, a slow one in `start_async` under `{:triage, {instance, slug}}`, whose
  result goes to `finished/3`. Both end in a toast. Until a row's slow action
  ends, that row's other clicks do nothing, so a double click acts once.
  """
  @spec handle(map(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def handle(params, socket) do
    case parse(params) do
      nil ->
        socket

      {action, slug, instance, session} = asked ->
        row = {instance, slug}

        cond do
          row in pending(socket) ->
            socket

          slow?(asked) ->
            slow(socket, row, fn -> run(action, slug, instance, session) end)

          true ->
            say(run(action, slug, instance, session))
            socket
        end
    end
  end

  @doc "Runs `act` of a linked row's menu off the page's process, as `handle/2` does a slow action."
  @spec linked({String.t(), String.t()}, String.t(), map(), Phoenix.LiveView.Socket.t()) ::
          Phoenix.LiveView.Socket.t()
  def linked({instance, slug} = row, act, body, socket) do
    if row in pending(socket),
      do: socket,
      else: slow(socket, row, fn -> LinkedRows.run(instance, slug, act, body) end)
  end

  defp slow(socket, row, fun) do
    socket
    |> put_private(:triage, MapSet.put(pending(socket), row))
    |> start_async({:triage, row}, fun)
  end

  @doc "What an event for many rows sends of one."
  @spec ask(map()) :: map()
  def ask(row),
    do: %{
      slug: if(row[:instance], do: row[:there] || row.ref, else: row.slug),
      instance: row[:instance]
    }

  @doc """
  Dismisses every stuck row a `dismiss_all` event names. This machine's go at once
  with one toast, and another machine's each like a tap of their own.
  """
  @spec dismiss_all(map(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def dismiss_all(%{"rows" => rows}, socket) when is_list(rows) do
    asked = for %{"slug" => slug} = row when is_binary(slug) <- rows, do: {slug, row["instance"]}
    {here, there} = Enum.split_with(asked, &(elem(&1, 1) == nil))
    results = for {slug, nil} <- here, do: run(:dismiss, slug)
    done = Enum.count(results, &match?({:info, _toast}, &1))

    if done > 0, do: say({:info, "Dismissed #{done}."})

    if done < length(results),
      do: say({:error, "#{length(results) - done} could not be dismissed."})

    Enum.reduce(there, socket, fn {slug, instance}, socket ->
      handle(%{"do" => "dismiss", "slug" => slug, "instance" => instance}, socket)
    end)
  end

  def dismiss_all(_params, socket), do: socket

  @doc """
  Settles, snoozes, pins or unpins the rows a `select_tuck` event names (ontic.web.shell.req.row_select).
  This machine's go at once with a toast. Another machine's go over the link, and once it
  answered, the toast counts them too and its one Undo is for all of them. A second one says
  what stayed and why.
  """
  @spec tuck_all(map(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def tuck_all(%{"rows" => rows, "do" => act} = params, socket)
      when is_list(rows) and act in ~w(settle snooze pin unpin) do
    rows =
      for %{"slug" => slug, "name" => name} = row when is_binary(slug) and is_binary(name) <- rows,
          do: row

    {here, there} = Enum.split_with(rows, &(&1["instance"] == nil))

    if rows == [] or tucking?(socket) do
      socket
    else
      done = for row <- here, do: {row, tuck_here(row["slug"], act, params["pick"])}

      say(tucked(done, act))

      if there == [] do
        socket
      else
        slow(socket, {nil, :tucked}, fn ->
          tucked(done ++ tuck_there(there, act, params), act)
        end)
      end
    end
  end

  def tuck_all(_params, socket), do: socket

  @doc "Whether a batch still waits for another machine."
  @spec tucking?(Phoenix.LiveView.Socket.t()) :: boolean()
  def tucking?(socket), do: {nil, :tucked} in pending(socket)

  defp tuck_here(slug, act, pick) do
    case {act, record(slug)} do
      {_act, nil} -> {:error, "That thread is gone."}
      {"settle", record} -> settle(record)
      {"snooze", record} -> snooze(record, pick)
      {"pin", record} -> pin(record)
      {"unpin", record} -> unpin(record)
    end
  end

  defp tuck_there(rows, act, params) do
    case LinkedRows.body(act, params, %{}) do
      {:ok, body} ->
        rows
        |> Task.async_stream(
          &{&1, LinkedRows.run(&1["instance"], &1["slug"], act, body)},
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, answer} -> answer end)

      {:error, _words} = error ->
        Enum.map(rows, &{&1, error})
    end
  end

  # What one row did reads as it does alone, which names it.
  defp tucked([], _act), do: []
  defp tucked([{_row, toast}], _act), do: [toast]

  defp tucked(answers, act) do
    done = for {_row, {:info, message}} <- answers, do: message
    failed = for {row, {:error, words}} <- answers, do: {row, words}

    word =
      %{"settle" => "settled", "snooze" => "snoozed", "pin" => "pinned", "unpin" => "unpinned"}[
        act
      ]

    info =
      case done do
        [] ->
          []

        [message] ->
          [{:info, message}]

        _many ->
          text = "#{String.capitalize(word)} #{length(done)} threads."
          [{:info, Shell.undo_all_flash(text, done)}]
      end

    info ++ stayed(failed, word)
  end

  defp stayed([], _word), do: []

  defp stayed(failed, word) do
    names = Enum.map(failed, fn {row, _words} -> "“#{row["name"]}”" end)
    why = failed |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.join(" ")
    [{:error, "Not #{word}: #{Enum.join(names, ", ")}. #{why}"}]
  end

  @doc """
  The replies `list` shows in Needs you that came until `until`, the newest one on the page
  they tapped. One that came between that page and the tap stays unread.
  """
  @spec drawn_replies(map(), String.t() | nil) :: map()
  def drawn_replies(list, until) do
    with %{replies: replies} <- list.needs,
         {:ok, until, _offset} <- DateTime.from_iso8601(until || "") do
      rows =
        for %{at: at} = row <- replies, DateTime.compare(at, until) != :gt do
          %{"slug" => row.slug, "instance" => row.instance, "at" => DateTime.to_iso8601(at)}
        end

      %{"rows" => rows}
    else
      _none -> %{"rows" => []}
    end
  end

  @doc """
  Reads the replies `drawn_replies/2` names (ontic.web.shell.req.mark_replies). This
  machine's go at once, another machine's over the link, and one toast with Undo says how
  many. A machine that does not take it keeps its replies unread, and the page says so.
  """
  @spec mark_replies(map(), Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def mark_replies(%{"rows" => rows}, socket) when is_list(rows) do
    key = {nil, :replies}
    rows = for %{"slug" => slug, "at" => at} = row when is_binary(slug) <- rows, do: {row, at}
    {here, there} = Enum.split_with(rows, fn {row, _at} -> row["instance"] == nil end)

    if key in pending(socket) do
      socket
    else
      read = for {row, at} <- here, seen = read_here(row["slug"], at), do: seen(row, seen)

      if there == [] do
        say(replies_read(read, []))
        socket
      else
        socket
        |> put_private(:triage, MapSet.put(pending(socket), key))
        |> start_async({:triage, key}, fn -> read_replies(read, there) end)
      end
    end
  end

  def mark_replies(_params, socket), do: socket

  @doc false
  # The rows of other machines, each with the time of its reply, after the ones `read` here.
  def read_replies(read, there) do
    {far, failed} = each_machine(there, &read_there/2)
    replies_read(read ++ far, failed)
  end

  @doc "Undo of `mark_replies/2`: the dots it took away come back. Answers the errors in words."
  @spec unmark_replies([map()]) :: [String.t()]
  def unmark_replies(rows) do
    {here, there} = Enum.split_with(rows, &(&1["instance"] == nil))

    for %{"slug" => slug, "seen" => seen} <- here,
        {agent, thread_id} <- [owner_of(slug)],
        {:ok, seen, _offset} <- [DateTime.from_iso8601(seen)],
        do: Act.unread(agent, thread_id, seen)

    {_done, failed} =
      there
      |> Enum.map(&{&1, &1["seen"]})
      |> each_machine(&act_there(&1, "unread", %{"seen" => &2}))

    Enum.map(failed, &(&1 <> " Its replies stay read."))
  end

  defp seen(row, seen), do: row |> Map.take(~w(slug instance)) |> Map.put("seen", seen)

  defp read_here(slug, at) do
    with {:ok, at, _offset} <- DateTime.from_iso8601(at),
         {agent, thread_id} <- owner_of(slug),
         do: Act.read(agent, thread_id, at),
         else: (_gone -> nil)
  end

  defp owner_of(slug) do
    case record(slug) do
      %Thread{} = thread -> {Agents.get(thread.agent_id), thread.id}
      %Agent{} = agent -> {agent, nil}
      nil -> nil
    end
  end

  defp read_there(row, at) do
    with {:ok, answer} <- act_there(row, "read", %{"at" => at}),
         do: {:ok, answer["seen"] && seen(row, answer["seen"])}
  end

  defp act_there(row, act, body),
    do: Ontic.Fleet.Remote.thread_act(row["instance"], row["slug"], act, body)

  # Machines side by side, the rows of one after each other. One that does not answer or does
  # not know the act is asked once.
  defp each_machine(rows, act) do
    rows
    |> Enum.group_by(fn {row, _at} -> row["instance"] end)
    |> Task.async_stream(
      fn {name, rows} ->
        Enum.reduce_while(rows, {[], []}, fn {row, value}, {done, _failed} ->
          case act.(row, value) do
            {:ok, answer} -> {:cont, {[answer | done], []}}
            # The thread is gone or outside what this machine may see.
            {:error, {:refused, _words}} -> {:cont, {done, []}}
            {:error, reason} -> {:halt, {done, [unanswered(reason, name)]}}
          end
        end)
      end,
      timeout: :infinity
    )
    |> Enum.reduce({[], []}, fn {:ok, {done, failed}}, {all, problems} ->
      {all ++ Enum.reject(done, &is_nil/1), problems ++ failed}
    end)
  end

  defp unanswered(:updating, name), do: "#{name} runs an older Ontic, which cannot do this."
  defp unanswered(_reason, name), do: "#{name} did not answer."

  defp replies_read(read, failed) do
    count = length(read)

    info =
      if count > 0 do
        words = if count == 1, do: "Marked 1 reply read.", else: "Marked #{count} replies read."
        [{:info, Shell.replies_undo_flash(words, read)}]
      else
        []
      end

    info ++ for(words <- failed, do: {:error, words <> " Its replies stay unread."})
  end

  defp pending(socket), do: socket.private[:triage] || MapSet.new()

  @doc "Puts up what `row`'s slow action answered and lets the row act again."
  @spec finished(
          Phoenix.LiveView.Socket.t(),
          {String.t() | nil, String.t() | :replies | :tucked},
          {:ok, toast() | [toast()]} | {:exit, term()}
        ) :: Phoenix.LiveView.Socket.t()
  def finished(socket, row, result) do
    case result do
      {:ok, toast} -> say(toast)
      {:exit, _} -> say({:error, "That did not finish. Open the thread to see where it stands."})
    end

    put_private(socket, :triage, MapSet.delete(pending(socket), row))
  end

  defp say(toasts) when is_list(toasts), do: Enum.each(toasts, &say/1)

  defp say({kind, message}) do
    Shell.flash(kind, message)
    :ok
  end

  @doc """
  Does `action` to the thread or worker `slug`, on `instance` when it runs on
  another machine. A Retry runs only while the row is still stuck, on `session`
  when the row named it.
  """
  @spec run(action(), String.t(), String.t() | nil, String.t() | nil) :: toast() | []
  def run(action, slug, instance \\ nil, session \\ nil)

  def run(:dismiss, slug, instance, session) when is_binary(instance) do
    if LinkedRows.chat?(instance, slug),
      do: LinkedRows.run(instance, slug, "dismiss"),
      else: operate_worker(:dismiss, slug, instance, session)
  end

  def run(:retry, slug, instance, session) when is_binary(instance) do
    if LinkedRows.chat?(instance, slug),
      do: LinkedRows.retry(instance, slug, session),
      else: operate_worker(:retry, slug, instance, session)
  end

  def run(action, slug, instance, _session)
      when is_binary(instance) and action in [:settle, :unsettle, :wake],
      do: LinkedRows.run(instance, slug, Atom.to_string(action))

  def run(_action, _slug, instance, _session) when is_binary(instance),
    do: {:error, "Open #{instance} to change this thread."}

  def run(action, slug, nil, session) do
    case {action, record(slug)} do
      {:dismiss, nil} -> dismiss_worker(slug)
      {:retry, nil} -> retry_worker(slug, session || true)
      {_action, nil} -> {:error, "That thread is gone."}
      {:dismiss, record} -> dismiss_chat(record)
      {:retry, record} -> retry_chat(record, session || true)
      # It never started, so it does not read as stuck.
      {:try_again, nil} -> retry_worker(slug, nil)
      {:try_again, record} -> retry_chat(record, nil)
      {:settle, record} -> settle(record)
      {:unsettle, record} -> undone(unsettle(record))
      {:wake, record} -> undone(wake(record))
    end
  end

  defp operate_worker(action, ref, instance, session) do
    {:remote, action, instance, ref}
    |> WorkerCards.outcome(
      {:ok,
       Ontic.Fleet.Remote.operate_worker(instance, action, %{
         "ticket_ref" => ref,
         "session_id" => session
       })}
    )
  end

  @doc "The project or standalone thread, or the chat agent, a row's slug names; nil for a worker."
  @spec record(String.t()) :: Thread.t() | Agent.t() | nil
  def record(slug) do
    with nil <- Threads.get(slug), do: chat_agent(slug)
  end

  defp chat_agent(slug) do
    case Agents.get(slug) do
      %Agent{kind: :chat} = agent -> agent
      _other -> nil
    end
  end

  @doc "Settles a thread or an agent's own chat, with Undo."
  @spec settle(Thread.t() | Agent.t()) :: toast()
  def settle(record) do
    case put_settled(record) do
      {:ok, record} -> undo("Settled “#{name(record)}”.", "shell_unsettle", record)
      {:error, _reason} -> refused(record)
    end
  end

  # A chat settled before it got stuck keeps its old time, which its later end
  # beats, so it is brought back first.
  defp dismiss_chat(record) do
    with {:ok, record} <- unsettle(record),
         {:ok, record} <- put_settled(record) do
      undo("Dismissed “#{name(record)}”.", "shell_unsettle", record)
    else
      {:error, _reason} -> refused(record)
    end
  end

  @doc "Snoozes a thread or an agent's own chat until `pick` (`Ontic.Threads.snooze_until/2`), with Undo."
  @spec snooze(Thread.t() | Agent.t(), String.t()) :: toast()
  def snooze(record, pick) do
    with {:ok, until} <- Threads.snooze_until(pick),
         {:ok, record} <- put_snoozed(record, until) do
      undo("Snoozed until #{Ontic.Stamp.stamp(record.snoozed_until)}.", "shell_wake", record)
    else
      {:error, :not_tuckable} -> refused(record)
      _past_or_bad -> {:error, "Pick a time still ahead to snooze this thread."}
    end
  end

  defp put_settled(%Thread{} = thread), do: tell_home(Threads.settle(thread))
  defp put_settled(%Agent{} = agent), do: tell_home(Agents.settle(agent))

  # Home counts a stuck chat until it is settled, so an open page reads that again at once.
  defp tell_home(result) do
    Attention.broadcast()
    result
  end

  defp put_snoozed(%Thread{} = thread, until), do: Threads.snooze(thread, until)
  defp put_snoozed(%Agent{} = agent, until), do: Agents.snooze(agent, until)

  @doc """
  Pins a thread, an agent's own chat or a worker on top (ontic.web.shell.req.thread_pins),
  with Undo.
  """
  @spec pin(Thread.t() | Agent.t() | Worker.t()) :: toast()
  def pin(record) do
    case put_pin(record) do
      {:ok, record} -> undo("Pinned “#{name(record)}”.", "shell_unpin", record)
      {:error, reason} -> unpinnable(reason, record)
    end
  end

  @doc "Takes a pin away. Undo gives the row the place among the pins it had."
  @spec unpin(Thread.t() | Agent.t() | Worker.t()) :: toast()
  def unpin(record) do
    case put_unpin(record) do
      {:ok, _record} ->
        {:info, flash} = undo("Unpinned “#{name(record)}”.", "shell_pin", record)
        at = record.pinned_at && DateTime.to_iso8601(record.pinned_at)
        {:info, put_in(flash, [:undo_value, :at], at)}

      {:error, reason} ->
        unpinnable(reason, record)
    end
  end

  @doc "Pins `record`, with `at` as the time an unpin took away."
  @spec put_pin(Thread.t() | Agent.t() | Worker.t(), DateTime.t() | nil) ::
          {:ok, Thread.t() | Agent.t() | Worker.t()} | {:error, term()}
  def put_pin(record, at \\ nil)
  def put_pin(%Thread{} = thread, at), do: tell_page(Threads.pin(thread, at))
  def put_pin(%Agent{} = agent, at), do: Agents.pin(agent, :owner, at)
  def put_pin(%Worker{ticket_ref: ref}, at), do: Workers.pin(ref, at)

  @doc "Unpins `record`."
  @spec put_unpin(Thread.t() | Agent.t() | Worker.t()) ::
          {:ok, Thread.t() | Agent.t() | Worker.t()} | {:error, term()}
  def put_unpin(%Thread{} = thread), do: tell_page(Threads.unpin(thread))
  def put_unpin(%Agent{} = agent), do: Agents.unpin(agent)
  def put_unpin(%Worker{ticket_ref: ref}), do: Workers.unpin(ref)

  # The thread's own menu says Pin or Unpin, so its open pages read it again.
  defp tell_page({:ok, %Thread{} = thread} = done) do
    Shell.moved(thread)
    done
  end

  defp unpinnable(words, _record) when is_binary(words), do: {:error, words}

  defp unpinnable(_reason, record),
    do: {:error, "Ontic could not pin #{name(record)}. Try again."}

  @doc "Brings a settled thread or agent's chat back."
  @spec unsettle(Thread.t() | Agent.t()) :: {:ok, Thread.t() | Agent.t()} | {:error, term()}
  def unsettle(%Thread{} = thread), do: tell_home(Threads.unsettle(thread))
  def unsettle(%Agent{} = agent), do: tell_home(Agents.unsettle(agent))

  @doc "Wakes a snoozed thread or agent's chat."
  @spec wake(Thread.t() | Agent.t()) :: {:ok, Thread.t() | Agent.t()} | {:error, term()}
  def wake(%Thread{} = thread), do: Threads.wake(thread)
  def wake(%Agent{} = agent), do: Agents.unsnooze(agent)

  defp undone({:ok, record}), do: {:info, "Brought back “#{name(record)}”."}

  defp undone({:error, _reason}),
    do: {:error, "Ontic could not bring this thread back. Try again."}

  defp undo(text, event, %Worker{ticket_ref: ref}),
    do: {:info, Shell.undo_flash(text, event, {:worker, ref})}

  defp undo(text, event, %Agent{id: id}), do: {:info, Shell.undo_flash(text, event, {:agent, id})}
  defp undo(text, event, %Thread{id: id}), do: {:info, Shell.undo_flash(text, event, id)}

  defp refused(record), do: {:error, "#{name(record)} always stays in the sidebar."}

  defp name(%Agent{name: name}), do: name
  defp name(%Worker{title: title, ticket_ref: ref}), do: title || ref
  defp name(%Thread{title: title}) when title in [nil, ""], do: "this thread"
  defp name(%Thread{title: title}), do: Thread.display_title(title)

  defp dismiss_worker(ref) do
    case Workers.dismiss(Workers.owner(), ref) do
      {:ok, answer} -> {:info, WorkerCards.dismissed_flash(ref, answer)}
      {:error, message} -> {:error, message}
    end
  end

  defp retry_worker(ref, stuck) do
    worker = Workers.get(ref)
    run = if worker, do: [harness: worker.harness, profile: worker.profile], else: []

    case Workers.retry(Workers.owner(), ref, [stuck: stuck] ++ run) do
      {:ok, %{status: "queued"}} -> {:info, "Queued #{ref} to run again."}
      {:ok, _answer} -> {:info, "Running #{ref} again."}
      {:error, message} -> {:error, message}
    end
  end

  # The pair the thread already runs on, as its own Retry offers first.
  defp retry_chat(record, stuck) do
    {agent, thread_id, pair} =
      case record do
        %Thread{} = thread ->
          {Agents.get(thread.agent_id), thread.id, {thread.harness, thread.profile}}

        %Agent{} = agent ->
          version = Agents.current_version(agent)
          {agent, nil, {version.harness, version.profile}}
      end

    case OnticWeb.ThreadLive.Thread.retry_on(agent, thread_id, pair, stuck: stuck) do
      {:ok, _session} -> {:info, "Running “#{name(record)}” again."}
      {:error, {:refused, text}} when is_binary(text) -> {:error, text}
      {:error, _reason} -> {:error, "Ontic could not run it again. Open the thread to see why."}
    end
  end
end
