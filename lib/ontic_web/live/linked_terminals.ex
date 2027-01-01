defmodule OnticWeb.LinkedTerminals do
  @moduledoc """
  The terminals of a linked machine's thread in the workbench here (ontic.terminals.page_linked).
  `OnticWeb.ThreadTerminals` hands over what has to ask that machine, and keeps the rest.

  Each request goes out beside the page, since that machine can take seconds to answer. Its last
  answer says whether there is a way to it (`term_way`), and no other word of a page counts for
  that: a socket that closes only makes the page ask again.
  """
  import Phoenix.Component, only: [assign: 2, update: 3]

  import Phoenix.LiveView,
    only: [push_event: 3, connected?: 1, send_update_after: 3, start_async: 3]

  alias Ontic.{Fleet, Holds, Terminals}
  alias Ontic.Attention.Row
  alias Ontic.Holds.Hold
  alias Ontic.Terminals.Linked

  alias OnticWeb.{
    LinkedTerminalSocket,
    SetupPages,
    TerminalComponents,
    ThreadPanel,
    ThreadTerminals
  }

  @ways ~w(offline one_way updating not_allowed)a
  # That machine reads its settings anew after an edit, and can find them half written once.
  @look_again_ms 3_000

  @doc "What a panel starts with, beside `ThreadTerminals.none/0`."
  def none,
    do: [
      term_way: nil,
      term_asked?: false,
      term_busy?: false,
      term_tried?: false,
      term_running: [],
      term_wanted: nil
    ]

  @doc """
  Whether the list may have changed there, or the way to it. The thread's stream tells of the list,
  and nobody of the way.
  """
  def again?(%{assigns: %{thread: nil, terminals: [_ | _]} = now}, before, anew?),
    do: anew? or is_nil(now.away) != is_nil(before.away)

  def again?(_socket, _before, _anew?), do: false

  @doc """
  Asks for the terminals once the panel is open, and then also while it is closed, since the rows
  of the messages go by its list. A thread that has none there is not asked for again and again.
  """
  def read(%{assigns: %{open: false, terminals: nil}} = socket), do: socket
  def read(%{assigns: %{term_asked?: true, terminals: nil}} = socket), do: socket
  def read(socket), do: ask(socket, fn -> false end)

  defp ask(%{assigns: %{thread_key: {instance, slug} = place}} = socket, first) do
    if connected?(socket) do
      socket
      |> assign(term_asked?: true)
      |> start_async(:terminals_there, fn ->
        tried? = first.()
        {place, Linked.shown(instance, slug), tried?}
      end)
    else
      socket
    end
  end

  @doc "What that machine answered. An answer for the thread that was open before is none."
  def there({:ok, {place, answer, tried?}}, %{assigns: %{thread_key: place}} = socket),
    do: listed(answer, tried?, socket)

  def there({:ok, {place, act, id, answer}}, %{assigns: %{thread_key: place}} = socket),
    do: did(act, id, answer, socket)

  def there({:exit, _reason}, socket) do
    words = "That machine gave no answer that Ontic can read. Try again."
    assign(socket, term_busy?: false, term_failed: %{words: words, failure: nil})
  end

  def there(_left, socket), do: socket

  defp listed(answer, tried?, %{assigns: %{term_wanted: {id, tapped}}} = socket) do
    socket = listed(answer, tried?, assign(socket, term_wanted: nil))

    case {ThreadTerminals.one(socket, id), answer} do
      {%{}, _answer} -> ThreadTerminals.open(socket, id, tapped)
      {nil, {:ok, _list}} -> failed(:open, {:error, :no_such_terminal}, socket)
      {nil, no} -> failed(:open, no, socket)
    end
  end

  defp listed({:ok, now}, _tried?, socket) do
    ids = Enum.map(now, & &1.id)

    # One that left the list there ended. It stays with its last screen until they close it.
    ended =
      for %{id: id} = one <- socket.assigns.terminals || [],
          id not in ids,
          do: %{one | closed_at: one.closed_at || DateTime.utc_now()}

    all = Enum.sort_by(now ++ ended, &{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id})

    socket
    |> assign(terminals: all, term_way: nil, term_tried?: false)
    |> update(:term, fn at -> if Enum.any?(all, &(&1.id == at)), do: at end)
    |> update(:term_failed, fn failed ->
      if is_map_key(failed || %{}, :way), do: nil, else: failed
    end)
  end

  defp listed({:error, why}, tried?, socket) when why in @ways do
    socket |> no_way(why) |> update(:term_tried?, &((&1 or tried?) and why == :offline))
  end

  # The thread has no terminals there, as one without a record has none here.
  defp listed({:error, :no_such_terminal}, _tried?, socket), do: socket
  defp listed({:error, _why}, _tried?, socket), do: update(socket, :terminals, &(&1 || []))

  defp no_way(%{assigns: %{term_way: before, term: term}} = socket, why) do
    if why == :not_allowed and before != why and term != nil,
      do: look_again_later(socket.assigns)

    socket |> assign(term_way: why) |> update(:terminals, &(&1 || []))
  end

  defp look_again_later(%{window?: true}),
    do: Process.send_after(self(), :look_again, @look_again_ms)

  defp look_again_later(%{id: id}),
    do: send_update_after(ThreadPanel, [id: id, terminals_changed: true], @look_again_ms)

  defp did(:new, like, {:ok, terminal}, socket),
    do: shown(if(like, do: ThreadTerminals.leave(socket, like), else: socket), terminal)

  defp did(:code, {key, now?}, {:ok, %{terminal: %{id: id} = terminal} = sent}, socket) do
    socket = shown(socket, terminal)

    case sent do
      # An older Ontic does not say which run it is, so nobody hears of its end.
      %{run: nil} ->
        socket

      %{ran?: true, run: run} ->
        socket = update(socket, :term_running, &[run | &1])
        ThreadTerminals.code({:ok, {:ran, run, key, id}}, socket)

      %{run: run} ->
        ThreadTerminals.code({:ok, {:waits, {:ok, run}, key, id, now?}}, socket)
    end
  end

  # The words stand in the workbench, which a click on Run did not open.
  defp did(:code, {_key, now?}, {:error, _why} = no, socket) do
    socket = failed(:code, no, socket)
    if now?, do: push_event(socket, "terminal_waits", %{}), else: socket
  end

  defp did(:close, id, answer, socket) when answer in [:ok, {:error, :no_such_terminal}],
    do: ThreadTerminals.leave(socket, id)

  defp did(:share, _id, :ok, socket), do: read(socket)
  defp did(act, _id, {:error, _why} = no, socket), do: failed(act, no, socket)

  defp shown(socket, %{id: id} = terminal) do
    socket
    |> assign(term_busy?: false, term_way: nil)
    |> update(:terminals, &(Enum.reject(&1 || [], fn one -> one.id == id end) ++ [terminal]))
    |> ThreadTerminals.open(id)
    |> read()
  end

  defp failed(act, {:error, why}, socket) do
    socket =
      socket
      |> assign(term_busy?: false, term_failed: refusal(act, why, socket))
      |> update(:terminals, &(&1 || []))

    if why in @ways, do: no_way(socket, why), else: socket
  end

  defp refusal(_act, why, _socket) when why in @ways, do: %{way: why}

  defp refusal(act, :no_such_terminal, %{assigns: %{thread_key: {name, _}}})
       when act in [:new, :code],
       do: %{words: "This thread has no terminals on #{name}.", failure: nil}

  defp refusal(_act, why, %{assigns: %{thread_key: {name, _}}}),
    do: %{words: words(why, name), failure: nil}

  defp words(:full, _name),
    do: "This thread has #{Terminals.most()} terminals. End one to open another."

  defp words(:unavailable, name),
    do:
      "#{name} has no terminal program that Ontic can use. Open a terminal there to see what it needs."

  defp words(:no_folder, _name), do: "The folder of this thread is not ready yet."
  defp words(:no_such_terminal, name), do: "That terminal is not on #{name} any more."
  defp words({:refused, words}, _name), do: words

  @doc """
  Shows a terminal there, also one that this list has not read yet. `tapped` is the hold whose row
  led here.
  """
  def show(socket, id, tapped \\ nil) do
    socket = ThreadTerminals.open(socket, id, tapped)
    there? = ThreadTerminals.one(socket, id) != nil
    wanted = [term_wanted: {id, tapped}, term_asked?: false]
    socket = if there?, do: socket, else: assign(socket, wanted)
    if there? and !socket.assigns.term_way, do: socket, else: read(socket)
  end

  @doc """
  Whether a tap on the command that `row` holds there can show its terminal `id` with the tray.
  Where that machine is away, or said nothing of its terminals, the card of the hold opens.
  """
  def shows?(%{away: nil, term_way: nil} = panel, id, %Row{} = row) do
    there? =
      if panel.terminals in [nil, []],
        do: id in (panel.term_there || []),
        else: Enum.any?(panel.terminals, &(&1.id == id and &1.closed_at == nil))

    there? and answers?(row)
  end

  def shows?(_panel, _id, _row), do: false

  defp answers?(row), do: "approve" in Fleet.Remote.offered(row)

  @doc "The hold of a row there, for the tray. It has no id here, and the row's answers it."
  def held(%Row{id: id, data: %{hold: hold}}), do: %{hold | id: id}

  @doc "What `instance` holds of commands in its terminal `id`, the oldest first, as rows."
  def holds(instance, id) do
    rows =
      for %Row{data: %{instance: ^instance, down: false, hold: %Hold{} = hold}} = row <-
            Fleet.Remote.rows(),
          match?(%{id: ^id}, Holds.terminal(hold)),
          answers?(row),
          do: row

    Enum.sort_by(rows, &asked_at(&1.data.hold))
  end

  @doc "When a hold there was asked, to sort by, since its number stays on that machine."
  def asked_at(%Hold{inserted_at: at}), do: at && DateTime.to_unix(at, :microsecond)

  @doc "An event of the panel that has to ask that machine."
  # A row of the messages names one that this list may not have read yet.
  def event("terminal", %{"id" => id}, socket), do: {:noreply, show(socket, id)}

  def event("terminal_new", _params, socket), do: {:noreply, create(socket, nil)}

  # That machine picks the terminal, so the code goes to none here, and the list need not be read.
  def event("terminal_code", %{"text" => text, "lang" => lang} = params, socket)
      when is_binary(text) and is_binary(lang) do
    now? = params["now"] == true
    key = if is_binary(params["key"]), do: params["key"]
    code = %{text: text, lang: lang, at: socket.assigns.term, now: now?}

    if socket.assigns.term_busy?,
      do: {:noreply, socket},
      else:
        {:noreply,
         socket
         |> assign(term_busy?: true, term_failed: nil)
         |> send_off(:code, {key, now?}, &Linked.code(&1, &2, code))}
  end

  def event("terminal_again", %{"id" => id}, socket) do
    case ThreadTerminals.one(socket, id) do
      %{closed_at: %{}} -> {:noreply, create(socket, id)}
      _open_or_gone -> {:noreply, socket}
    end
  end

  def event("terminal_end", %{"id" => id}, socket),
    do: {:noreply, act(socket, :close, id, &Linked.close(&1, &2, id))}

  def event("terminal_share", %{"id" => id, "value" => value}, socket)
      when value in ["private", "read"] do
    access = String.to_existing_atom(value)
    {:noreply, act(socket, :share, id, &Linked.share(&1, &2, id, access))}
  end

  def event("terminal_native", %{"id" => id}, socket) do
    {instance, slug} = socket.assigns.thread_key

    case ThreadTerminals.one(socket, id) do
      %{closed_at: nil} ->
        {:noreply,
         socket
         |> assign(term_native: %{id: id, went: :opening})
         |> start_async(:terminal_native, fn -> {id, Linked.open_native(instance, slug, id)} end)}

      _ended_or_gone ->
        {:noreply, socket}
    end
  end

  def event("terminal_token", %{"id" => id}, socket) do
    %{thread_key: {instance, slug}, scope: scope} = socket.assigns

    with %{closed_at: nil} <- ThreadTerminals.one(socket, id),
         :ok <- Linked.way(instance),
         {:ok, token} <- LinkedTerminalSocket.token(scope, instance, slug, id) do
      {:reply, %{token: token, at: "/live/linked-terminal/websocket"}, socket}
    else
      %{closed_at: %{}} -> {:reply, %{ended: true}, socket}
      _no_way -> {:reply, %{token: nil}, socket}
    end
  end

  # A line that breaks says nothing of why. That machine does, or that it does not answer.
  def event("terminal_now", %{"id" => id, "now" => now}, socket) when is_map(now) do
    if ThreadTerminals.one(socket, id) do
      socket = ThreadTerminals.say(socket, id, ThreadTerminals.heard(now))

      look? =
        is_map_key(now, "closed") or now["line"] == false or
          ((now["line"] == true or now["out"] == false) and socket.assigns.term_way != nil)

      {:noreply, if(look?, do: read(socket), else: socket)}
    else
      {:noreply, socket}
    end
  end

  def event("terminal_try", _params, %{assigns: %{thread_key: {instance, _slug}}} = socket) do
    {:noreply,
     ask(socket, fn ->
       Fleet.Peer.retry(instance)
       true
     end)}
  end

  def event(_event, _params, socket), do: {:noreply, socket}

  defp create(%{assigns: %{term_busy?: true}} = socket, _like), do: socket

  defp create(socket, like) do
    socket
    |> assign(term_busy?: true, term_failed: nil)
    |> send_off(:new, like, &Linked.create(&1, &2, like))
  end

  defp act(socket, act, id, ask),
    do: if(ThreadTerminals.one(socket, id), do: send_off(socket, act, id, ask), else: socket)

  defp send_off(%{assigns: %{thread_key: {instance, slug} = place}} = socket, act, id, ask),
    do:
      start_async(socket, {:terminal_there, act, id}, fn ->
        {place, act, id, ask.(instance, slug)}
      end)

  @doc "The stream that tells of the end of a command had a gap, so nobody knows of those that ran."
  def gap(%{assigns: %{term_runs: runs, term_running: running}} = socket) do
    socket = assign(socket, term_running: [])

    for run <- running, {key, id} <- [runs[run]], reduce: socket do
      socket -> ThreadTerminals.mark(socket, key, id, "See its terminal", false)
    end
  end

  ## For the page

  @doc "The path of a linked thread's page, or nil for a thread here."
  def place({name, slug}), do: Fleet.Remote.thread_path(name, slug)
  def place(_here), do: nil

  @doc """
  The machine of a linked thread and how it can be reached, or nil for a thread here. `change` is
  where its settings for this link open, or nil when they do not open from here.
  """
  def far(%{thread: nil, thread_key: {name, _slug}} = panel) do
    %{
      machine: name,
      way: panel.term_way,
      heard: heard(panel, name),
      tried?: panel.term_tried?,
      busy?: panel.term_busy?,
      change: SetupPages.path(name, "/instances?link=open")
    }
  end

  def far(_panel), do: nil

  defp heard(%{away: %{at: %DateTime{} = at}}, _name), do: at
  defp heard(_panel, name), do: with(%{last_seen_at: at} <- Fleet.Store.get(name), do: at)

  @doc "What the browser said of each terminal, with the way to its machine."
  def live(live, _terminals, nil), do: live

  def live(live, terminals, %{way: way}) do
    Map.new(terminals, fn %{id: id} = terminal ->
      {id, live |> TerminalComponents.now(terminal) |> Map.merge(%{way: way, far?: true})}
    end)
  end

  @doc "Under which name the browser keeps the draft of a linked thread's page."
  def draft({name, slug}), do: "peer:" <> Fleet.Remote.key(name, slug)

  @doc """
  Whether the page offers a terminal for the code of a linked thread's messages. What stands in the
  way there shows once they ask.
  """
  def offers?(far), do: far != nil and Terminals.on?()

  @doc "Whether the code of a message can only wait in a terminal there."
  def paste_only?(nil), do: false
  def paste_only?(%{machine: name}), do: not Linked.runs?(name)

  @doc "Whether nothing of that machine's terminals may stay on the page."
  def shut?(far), do: far != nil and far.way in (@ways -- [:offline])
end
