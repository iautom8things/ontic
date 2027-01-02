defmodule OnticWeb.ThreadTerminals do
  @moduledoc """
  The terminals of a thread, of an agent's own chat or of a worker in its workbench
  (ontic.terminals.page): which there are, which one
  is open and how it stands. `OnticWeb.ThreadPanel` keeps the state and hands its events on, and
  `OnticWeb.TerminalComponents` draws it.

  `OnticWeb.LinkedTerminals` has what a thread of a linked machine does in another way.

  While `Ontic.Terminals.on?/0` is false a thread has none and nothing is read.
  """
  require Logger

  import Phoenix.Component, only: [assign: 2, update: 3]

  import Phoenix.LiveView,
    only: [attach_hook: 4, connected?: 1, push_event: 3, send_update: 2, start_async: 3]

  alias Ontic.{Instances, Terminals}
  alias Ontic.Terminals.{Command, Fence, Hub, Setup}
  alias OnticWeb.{LinkedTerminals, TerminalComponents, TerminalSocket, ThreadPanel}
  alias OnticWeb.ThreadLive.Thread

  # What has to ask the machine of the thread.
  @asks ~w(terminal terminal_new terminal_code terminal_again terminal_end terminal_share terminal_native
           terminal_token terminal_now terminal_try)

  @doc "What a panel starts with."
  def none,
    do:
      [
        terminals: nil,
        term_on?: Terminals.on?(),
        term: nil,
        term_list?: true,
        term_live: %{},
        term_failed: nil,
        tapped: nil,
        term_taints: [],
        term_native: nil,
        term_runs: %{}
      ] ++ LinkedTerminals.none()

  @doc """
  Tells the panel of a thread page when a terminal of its thread came, ended or was shared. The
  panel tells the page in turn which commands of agents wait beside them.
  """
  def attach(socket) do
    socket = assign(socket, terminal_waits: nil, terminals_on?: Terminals.on?())

    if connected?(socket) do
      Phoenix.PubSub.subscribe(Ontic.PubSub, Terminals.topic())
      attach_hook(socket, :terminals, :handle_info, &told/2)
    else
      socket
    end
  end

  defp told({:terminals_changed, key}, socket), do: tell(socket, key, terminals_changed: true)

  # The owner turned terminals on or off on /instances.
  defp told({:terminals_switched, on?}, socket) do
    panel =
      case socket.assigns do
        %{remote: %{}} -> "workbench-linked"
        %{thread: %{slug: slug}} -> "workbench-" <> slug
        _no_thread -> nil
      end

    if panel, do: send_update(ThreadPanel, id: panel, terminals_switched: true)
    {:halt, assign(socket, terminal_waits: nil, terminals_on?: on?)}
  end

  # How a command of Ontic's ended (`Ontic.Terminals.Hub`).
  defp told({:terminal_ran, key, ran}, socket), do: tell(socket, key, terminal_ran: ran)

  defp told({:terminals_wait, key, waits}, socket),
    do: {:halt, assign(socket, terminal_waits: {key, waits})}

  defp told(_message, socket), do: {:cont, socket}

  defp tell(socket, key, news) do
    thread = socket.assigns[:thread]

    if Thread.conversation(thread) == key,
      do: send_update(ThreadPanel, [id: "workbench-" <> thread.slug] ++ news)

    {:halt, socket}
  end

  @doc "Of `waits`, what the page last heard, the commands that wait in the thread it shows now."
  def waits({key, waits}, thread), do: if(Thread.conversation(thread) == key, do: waits, else: [])
  def waits(nil, _thread), do: []

  @doc "Reads the terminals of the thread the panel shows. `anew?` when it is another thread."
  def read(socket, anew?) do
    socket = if anew?, do: assign(socket, none()), else: socket

    case Terminals.on?() && socket.assigns do
      %{thread: nil, thread_key: {_machine, _slug}} -> LinkedTerminals.read(socket)
      %{thread: thread} -> read_all(socket, Thread.conversation(thread))
      false -> socket
    end
  end

  # One whose program just ended stays with its last screen until they close it or come back.
  defp read_all(socket, nil), do: socket

  defp read_all(%{assigns: %{terminals: before}} = socket, key) do
    now = Terminals.shown(key)
    ids = Enum.map(now, & &1.id)

    ended =
      for %{id: id} <- before || [],
          id not in ids,
          row = Ontic.Repo.get(Terminals.Terminal, id),
          do: row

    all = Enum.sort_by(now ++ ended, &{DateTime.to_unix(&1.inserted_at, :microsecond), &1.id})

    socket
    |> assign(terminals: all)
    |> update(:term, fn at -> if Enum.any?(all, &(&1.id == at)), do: at end)
    |> read_facts(all, key)
  end

  defp read_facts(socket, terminals, key) do
    open = Enum.filter(terminals, &is_nil(&1.closed_at))

    if connected?(socket) do
      start_async(socket, :terminal_facts, fn ->
        {key, for(t <- open, do: {t, around(t)})}
      end)
    else
      socket
    end
  end

  # A browser that shows the terminal hears from its Hub, so the Hub's word counts before a look.
  defp around(terminal) do
    around = Hub.around(terminal.id)

    case if(around.idle == nil, do: Terminals.facts(terminal)) do
      {:ok, %{idle_shell?: idle?}} when is_boolean(idle?) -> %{around | idle: idle?}
      _known_or_unknown -> around
    end
  end

  def facts({:ok, {key, read}}, socket) do
    send(self(), {:terminals_wait, key, Hub.waits(read)})

    Enum.reduce(read, socket, fn {%{id: id}, %{idle: idle?}}, socket ->
      say(socket, id, %{idle?: idle?})
    end)
  end

  def facts({:exit, _reason}, socket), do: socket

  @doc "What became of installing tmux. A page that shows another thread meanwhile opens nothing."
  def installed(went, %{assigns: %{term_failed: %{busy?: true} = failed}} = socket) do
    case went do
      {:ok, :ok} ->
        create(socket)

      {:ok, {:error, words}} ->
        # The command stands there now, and Check again beside it.
        card = %{failed.setup | install?: false}
        assign(socket, term_failed: %{setup: card, again: words, busy?: false})

      {:exit, _reason} ->
        words = "Ontic could not see how the install ended."
        assign(socket, term_failed: %{failed | again: words, busy?: false})
    end
  end

  def installed(_went, socket), do: socket

  @doc "What became of opening a terminal in the app of its backend."
  def native({:ok, {id, :ok}}, socket), do: went(socket, id, :ok)
  def native({:ok, {id, {:error, :no_app}}}, socket), do: went(socket, id, :no_app)

  def native({:ok, {id, {:error, why}}}, socket) do
    Logger.warning("A terminal did not open in its app: #{inspect(why)}")
    went(socket, id, :failed, words(why))
  end

  def native({:exit, _reason}, %{assigns: %{term_native: %{id: id}}} = socket),
    do: went(socket, id, :failed)

  def native({:exit, _reason}, socket), do: socket

  # A linked machine sends its reason as words too.
  defp words({:refused, words}), do: words(words)
  defp words("" <> _ = words), do: words
  defp words(_why), do: nil

  defp went(socket, id, went, words \\ nil),
    do: assign(socket, term_native: %{id: id, went: went, words: words})

  @doc "An event of the panel whose name starts with terminal."
  def event(event, params, %{assigns: %{thread: nil, thread_key: {_, _}}} = socket)
      when event in @asks,
      do: LinkedTerminals.event(event, params, socket)

  def event("terminal", %{"id" => id}, socket), do: {:noreply, open(socket, id)}
  def event("terminal_away", _params, socket), do: {:noreply, assign(socket, term: nil)}

  def event("terminal_list", %{"on" => on?}, socket) when is_boolean(on?),
    do: {:noreply, assign(socket, term_list?: on?)}

  # How much fits into the panel, so that a new terminal starts at that size. It stays when they
  # go to another thread, since the panel does.
  def event("terminal_room", params, socket),
    do: {:noreply, assign(socket, term_room: Terminals.size(params["cols"], params["rows"]))}

  # The terminal opens by itself once tmux is there.
  def event("terminal_new", _params, %{assigns: %{term_failed: %{busy?: true}}} = socket),
    do: {:noreply, socket}

  def event("terminal_new", _params, socket), do: {:noreply, create(socket)}

  def event("terminal_install", _params, socket) do
    case socket.assigns.term_failed do
      %{setup: %{install?: true}, busy?: false} = failed ->
        {:noreply,
         socket
         |> assign(term_failed: %{failed | busy?: true, again: nil})
         |> start_async(:terminal_install, &Setup.install/0)}

      _runs_or_no_card ->
        {:noreply, socket}
    end
  end

  # The code of a message goes beside the terminal they are in, or else the last one that is
  # theirs, and a first one opens for it. There it waits until they run it.
  #
  # One plain line runs at once. Where it cannot, it waits as the rest does.
  def event("terminal_code", %{"text" => text, "lang" => lang} = params, socket)
      when is_binary(text) and is_binary(lang) do
    with true <- is_list(socket.assigns.terminals),
         {:ok, command} <- Fence.command(text, lang) do
      socket =
        case theirs(socket.assigns) do
          nil -> create(socket, title: Fence.title(command), origin: :run_in_terminal)
          terminal -> open(socket, terminal.id)
        end

      key = if is_binary(params["key"]), do: params["key"]
      {:noreply, send_code(socket, theirs(socket.assigns), command, key, params["now"] == true)}
    else
      _no_command -> {:noreply, socket}
    end
  end

  # The same title and folder, in the place of the one that ended.
  def event("terminal_again", %{"id" => id}, socket) do
    with_one(socket, id, fn
      %{closed_at: %{}} = ended ->
        Terminals.forget(ended)
        origin = if ended.origin == :agent, do: :human, else: ended.origin

        socket
        |> leave(ended.id)
        |> create(title: ended.title, cwd: ended.cwd, origin: origin)

      _open ->
        socket
    end)
  end

  def event("terminal_end", %{"id" => id}, socket) do
    with_one(socket, id, fn
      %{closed_at: %{}} = ended ->
        Terminals.forget(ended)
        leave(socket, ended.id)

      terminal ->
        case Terminals.close(terminal) do
          :ok ->
            leave(socket, terminal.id)

          {:error, why} ->
            failed = broke("This terminal could not be ended. Try again.", "End a terminal", why)
            assign(socket, term_failed: failed)
        end
    end)
  end

  def event("terminal_share", %{"id" => id, "value" => value}, socket)
      when value in ["private", "read"] do
    with_one(socket, id, fn
      %{access: :type} ->
        socket

      terminal ->
        Terminals.share(terminal, String.to_existing_atom(value))
        read(socket, false)
    end)
  end

  # It asks each app that is open, which can take 5 seconds each.
  def event("terminal_native", %{"id" => id}, socket) do
    with_one(socket, id, fn terminal ->
      if is_nil(terminal.closed_at) and Terminals.native?(terminal) do
        socket
        |> assign(term_native: %{id: id, went: :opening})
        |> start_async(:terminal_native, fn -> {id, Terminals.open_native(terminal)} end)
      else
        socket
      end
    end)
  end

  def event("terminal_native_seen", _params, socket),
    do: {:noreply, assign(socket, term_native: nil)}

  def event("terminal_taint_seen", %{"id" => id}, socket),
    do: {:noreply, update(socket, :term_taints, &[id | &1])}

  def event("terminal_token", %{"id" => id}, socket) do
    with %{closed_at: nil} = terminal <- one(socket, id),
         {:ok, token} <- TerminalSocket.token(socket.assigns.scope, terminal) do
      {:reply, %{token: token}, socket}
    else
      %{closed_at: %{}} -> {:reply, %{ended: true}, socket}
      _none -> {:reply, %{token: nil}, socket}
    end
  end

  # What the browser sees of an open terminal. The end comes from the row, which has the code.
  def event("terminal_now", %{"id" => id, "now" => now}, socket) when is_map(now) do
    with_one(socket, id, fn _terminal ->
      socket = say(socket, id, heard(now))

      if is_map_key(now, "closed"), do: read(socket, false), else: socket
    end)
  end

  def event(_event, _params, socket), do: {:noreply, socket}

  @doc "What a browser said of its terminal, as far as the page knows the words."
  def heard(now) do
    for {name, key, ok?} <- [
          {"foreground", :foreground, &(is_binary(&1) or is_nil(&1))},
          {"idle", :idle?, &is_boolean/1},
          {"hidden_input", :hidden_input, &is_boolean/1},
          {"owner", :owner, &(&1 in ["ontic", "other", nil])},
          {"cols", :cols, &is_integer/1},
          {"wider", :wider, &is_boolean/1},
          {"line", :line, &is_boolean/1},
          {"tired", :tired, &is_boolean/1},
          {"staged", :staged, &(is_nil(&1) or staged?(&1))},
          {"keyboard", :keyboard, &(&1 in ["owner", "agent"])},
          {"unsent", :unsent, &is_boolean/1},
          {"out", :out, &is_boolean/1}
        ],
        {:ok, value} <- [Map.fetch(now, name)],
        ok?.(value),
        into: %{},
        do: {key, if(key == :staged and value, do: staged(value), else: value)}
  end

  defp staged?(%{"id" => id, "command" => command, "by" => by} = staged),
    do: Enum.all?([id, command, by, staged["why"] || ""], &is_binary/1)

  defp staged?(_other), do: false

  defp staged(%{"id" => id, "command" => command, "by" => by} = staged),
    do: %{id: id, command: command, by: by, why: staged["why"], own?: by == Fence.from()}

  @doc "Keeps what the page learned of a terminal."
  def say(socket, id, more) do
    update(socket, :term_live, fn live ->
      Map.put(live, id, live |> Map.get(id, TerminalComponents.quiet()) |> Map.merge(more))
    end)
  end

  defp theirs(%{terminals: terminals, term: at}), do: Terminals.theirs(terminals, at)

  # The reason that none opened stands in the list already.
  defp send_code(socket, nil, _command, _key, _now?), do: socket

  defp send_code(socket, %{id: id} = terminal, command, key, now?) do
    start_async(socket, :terminal_code, fn ->
      case Command.send(terminal, command, now?) do
        {:ran, run} -> {:ran, run, key, id}
        {:waits, staged} -> {:waits, staged, key, id, now?}
      end
    end)
  end

  @doc "Whether the code of a message reached its terminal, and runs there or waits."
  def code({:ok, {:ran, run, key, id}}, socket),
    do: socket |> mark(key, id, "Running", false) |> follow(run, key, id)

  def code({:ok, {:waits, {:ok, run}, key, id, now?}}, socket) do
    socket = follow(socket, run, key, id)
    if now?, do: push_event(socket, "terminal_waits", %{}), else: socket
  end

  def code({:ok, {:waits, {:error, why}, _key, _id, _now?}}, socket), do: not_staged(socket, why)
  def code({:exit, why}, socket), do: not_staged(socket, why)

  # A quick command can end before this page knows its run.
  defp follow(%{assigns: %{term_runs: runs}} = socket, run, key, id) do
    case runs do
      %{^run => %{ms: _} = ran} -> ended(socket, ran, key, id)
      _runs -> assign(socket, term_runs: Map.put(runs, run, {key, id}))
    end
  end

  @doc "A command that Ontic ran in a terminal of this thread has ended."
  def ran(%{run: run} = ran, %{assigns: %{term_runs: runs}} = socket) do
    case runs do
      %{^run => {key, id}} -> ended(socket, ran, key, id)
      _runs -> assign(socket, term_runs: Map.put(runs, run, ran))
    end
  end

  # Without a code the time stands alone: nobody knows then how it went.
  defp ended(socket, %{run: run, code: code, ms: ms}, key, id) do
    words =
      Enum.join(if(code, do: ["Exit #{code}"], else: []) ++ [Ontic.Activity.duration(ms)], " · ")

    socket
    |> update(:term_runs, &Map.delete(&1, run))
    |> mark(key, id, words, code not in [0, nil])
  end

  @doc "Says at the code of a message what became of it."
  def mark(socket, nil, _id, _words, _failed?), do: socket

  def mark(socket, key, id, words, failed?) do
    now = %{key: key, terminal: id, words: words, failed: failed?}
    push_event(socket, "terminal_ran", now)
  end

  @doc "Whether a program runs in the terminal that the code of a message would go to."
  def busy?(%{terminals: nil}), do: false

  def busy?(%{term_live: live} = assigns) do
    terminal = theirs(assigns)
    terminal != nil and TerminalComponents.now(live, terminal).idle? == false
  end

  defp not_staged(socket, why) do
    words = "The code did not reach the terminal. Try again."
    assign(socket, term_failed: broke(words, "Put code beside a terminal", why))
  end

  defp create(%{assigns: %{thread: thread}} = socket, wanted \\ []) do
    terminals = socket.assigns.terminals || []

    with {:ok, domain, place} <- Thread.terminal_place(thread, socket.assigns.info[:session]),
         attrs = %{
           origin: wanted[:origin] || :human,
           cwd: wanted[:cwd] || place.cwd,
           project_id: place.project_id,
           size: socket.assigns[:term_room],
           title: wanted[:title] || Terminals.next_title(terminals)
         },
         {:ok, terminal} <- Terminals.create(Thread.conversation(thread), domain, attrs) do
      socket |> read(false) |> open(terminal.id)
    else
      {:error, :unavailable} -> assign(socket, term_failed: unusable(socket.assigns.term_failed))
      {:error, {:stopped, why}} -> assign(socket, term_failed: stopped(why))
      why -> assign(socket, term_failed: refusal(why))
    end
  end

  # A second look that finds the same has to show that it looked.
  defp unusable(before) do
    case Setup.card(Instances.name()) do
      nil ->
        %{words: "This machine has no terminal program that Ontic can use.", failure: nil}

      card ->
        again = if match?(%{setup: ^card}, before), do: "Checked again. Nothing changed yet."
        %{setup: card, again: again, busy?: false}
    end
  end

  defp stopped(why) do
    machine = Instances.name()
    words = Setup.stopped_words(machine, why)
    %{setup: Setup.stopped(machine, why), again: words, busy?: false}
  end

  # What a person can act on reads quietly. What broke offers the Operator.
  defp refusal({:error, :full}),
    do: %{
      words: "This thread has #{Terminals.most()} terminals. End one to open another.",
      failure: nil
    }

  defp refusal({:error, :no_folder}),
    do: %{words: "The folder of this thread is not there.", failure: nil}

  defp refusal(why),
    do: broke("The terminal could not be opened. Try again.", "Open a terminal", why)

  defp broke(words, what, why),
    do: %{
      words: words,
      failure: %{what: what, error: inspect(why), at: DateTime.utc_now(), modules: [Terminals]}
    }

  @doc """
  Shows a terminal of the list. `tapped` is the hold whose row led here, and the tray shows it
  before older ones.
  """
  def open(socket, id, tapped \\ nil) do
    if one(socket, id),
      do: assign(socket, term: id, tapped: tapped, at: nil, view: :work, term_failed: nil),
      else: socket
  end

  @doc "Takes a terminal out of the list."
  def leave(socket, id) do
    socket
    |> update(:terminals, fn all -> Enum.reject(all || [], &(&1.id == id)) end)
    |> update(:term, &if(&1 == id, do: nil, else: &1))
    |> update(:term_live, &Map.delete(&1, id))
    |> assign(term_failed: nil)
  end

  @doc "The terminal `id` of the list, or nil."
  def one(socket, id), do: Enum.find(socket.assigns.terminals || [], &(&1.id == id))

  defp with_one(socket, id, act) do
    case one(socket, id) do
      nil -> {:noreply, socket}
      terminal -> {:noreply, act.(terminal)}
    end
  end
end
