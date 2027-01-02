defmodule Ontic.Fleet.Peer do
  @moduledoc """
  One configured peer, kept live (ontic.platform.fleet_peer). It opens a
  channel through `Ontic.Fleet.Transport`, listens to the peer's
  `GET /peer/v1/events` and reads `GET /peer/v1/snapshot` when the stream
  opens and after each invalidation tick, one read at a time: a tick that
  lands while a read runs asks for one more read after it, never a second
  read beside it. A read may take 10 s, most other calls 3 s. A snapshot over
  256 KiB, unpacked, is refused and the peer reads Degraded.

  A read that takes too long drops nothing: the open stream shows that the machine
  is there, so an online peer stays Online with its last snapshot, and the read
  runs again after the backoff, not on each tick. A stream that goes silent ends
  the channel.

  What it learns goes into `Ontic.Fleet.Store` and out on the `fleet`
  topic as `{:fleet_changed, name, kind}`, and nowhere else: it never
  broadcasts on `attention`, and the events endpoint never listens on
  `fleet`, so two peers watching each other cannot echo.

  A channel that drops after the peer was online keeps it Online for a
  30 s grace window while it reconnects, so a follower ship's restart
  shows nothing. Reconnects back off 2 s, 5 s, 15 s, 30 s, then every
  60 s. A refused key shows at once. `retry/1` reads the key again and
  reconnects now. `instances.last_seen_at` is written at most every
  5 minutes; the store's copy follows every snapshot.

  Each request carries the key in `peers/<peer>.key` under the config
  directory as its bearer and this machine's name in `x-ontic-peer`.
  A snapshot read asks for every domain the peer allows, under any domain
  focus, so what waits there always counts here. The pages hide the rest
  (ontic.domains.req.peer_domains).

  It is the one drainer of the messages agents send between the two
  machines (`Ontic.Fleet.Outbox`, ontic.tools.remote_messages), one drain
  at a time. It pushes what this machine queued for the peer when the
  peer comes online, when a message is queued here and when a retry is
  due; it pulls what the peer queued for this machine when the stream
  opens, on each `outbox` event and a minute after a pull that failed, so
  the peer needs no key for this machine. From a peer whose agents may not
  write here (`Ontic.Instances.may_write_here?/1`) it pulls nothing.

  A peer that cannot open a connection here asks over the stream instead, with an `ask`
  event. `Ontic.Fleet.Line` checks and reads, and the answer goes back on this channel. The
  requests of its owner come as `request` events (`Ontic.Fleet.LineRequest`).

  A machine that this one cannot connect to is read over the stream it holds open here
  (`Ontic.Fleet.Transport.Line`), by the same process. That machine fetches its messages and
  runs the sync of facts and leads itself, so none of that starts here.
  """
  use GenServer

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.Fleet.{
    Answer,
    Copies,
    FactSync,
    Line,
    LineRequest,
    Outbox,
    Remote,
    Served,
    SnapshotRest
  }

  alias Ontic.Fleet.{Protocol, Restarting, SnapshotPolls, Store, Transport, WholeAnswer}
  alias Ontic.Projects.{Instance, LeadPin}
  alias Ontic.Repo
  alias OnticWeb.Peer.LineRoutes

  @topic "fleet"
  @artifacts_topic "fleet:artifacts"
  @tickets_topic "fleet:tickets"
  @looks_topic "fleet:looks"
  @backoff [2_000, 5_000, 15_000, 30_000, 60_000]
  @grace_ms to_timeout(second: 30)
  # Two heartbeats of 15 s that did not come, and 5 s for a slow line.
  @silent_ms to_timeout(second: 35)
  @seen_every_ms to_timeout(minute: 5)
  @pull_again_ms to_timeout(minute: 1)
  @steps_ms to_timeout(second: 30)
  @max_answers 8
  # Requests of the other machine's pages. A live thread holds its place while it is open, so
  # those cannot take the places of the reads.
  @max_requests %{read: 16, stream: 32}
  # Words for those that are too many. Past these a call hears nothing and runs into its own end.
  @max_refusals 8
  @answer_ms to_timeout(second: 30)
  # What a machine says it takes from the owner's pages here that changes something there.
  @acts ~w(eval_changes eval_sweeps updates machine_check)
  # A pause between two tries to connect, and the time a slow snapshot may take.
  @away_s 180
  @busy_ms 2_000
  @snapshot_max 256 * 1024
  # A busy machine needs longer for its snapshot than for any other call.
  @snapshot_ms to_timeout(second: 10)
  @stderr_max 4_096

  @doc """
  The topic peers announce changes on: `{:fleet_changed, name, kind}`, with the kind `:load`
  when only the CPU load and the capacity of the machine moved.
  """
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic(@topic)

  @doc """
  The topic for `{:linked_artifacts_changed, name}`: what agents made on the peer `name`
  changed, or may have while no stream was open. Pages that show it read it again.
  """
  @spec artifacts_topic() :: String.t()
  def artifacts_topic, do: Ontic.Env.test_topic(@artifacts_topic)

  @doc """
  The topic for `{:linked_tickets_changed, name}`, the same for the tickets and boards of a peer
  that has the step `:tickets_event` (`Ontic.Fleet.Protocol`).
  """
  @spec tickets_topic() :: String.t()
  def tickets_topic, do: Ontic.Env.test_topic(@tickets_topic)

  @doc """
  Says that the calling page shows what a worker on a linked machine does, until `look_away/0` or
  the end of its process. A step of such a worker is read at once while one does, and else within
  30 s. So only a page that draws those steps calls it, not every page that is open.
  """
  @spec look() :: :ok
  def look do
    lookers = lookers()
    first? = lookers == []
    if self() not in lookers, do: :ok = Phoenix.PubSub.subscribe(Ontic.PubSub, looks_topic())

    if first?,
      do: for(name <- running(), pid = whereis(name), do: GenServer.cast(pid, :looked))

    :ok
  end

  @doc "Says that the calling page shows no such step any more."
  @spec look_away() :: :ok
  def look_away, do: Phoenix.PubSub.unsubscribe(Ontic.PubSub, looks_topic())

  @doc "Whether a page here shows the steps of workers on linked machines now."
  @spec looked_at?() :: boolean()
  def looked_at?, do: lookers() != []

  defp lookers, do: for({pid, _} <- Registry.lookup(Ontic.PubSub, looks_topic()), do: pid)
  defp looks_topic, do: Ontic.Env.test_topic(@looks_topic)

  @doc "The largest snapshot a peer may send, in bytes."
  @spec snapshot_max() :: pos_integer()
  def snapshot_max, do: @snapshot_max

  @doc """
  The parts of a snapshot that move by the second. Its ETag leaves them out, so a 304 says
  them in the header `x-ontic-now`, and the event `load` says all but `at`. The times of the polls
  stand in its rows (`Ontic.Fleet.SnapshotPolls`), and that header says them too.
  """
  @spec moving() :: [String.t()]
  def moving, do: ~w(at host_load capacity telemetry)

  @doc """
  Where the key for `peer` lives: `peers/<peer>.key` in the config
  directory for the operator key, `peers/<peer>.<scope>.key` for an
  agent key. The same file on both machines holds the same key.
  """
  @spec key_path(String.t(), :operator | :agent_work | :agent_personal) :: Path.t()
  def key_path(peer, scope \\ :operator)

  def key_path(peer, :operator),
    do: Path.join([Ontic.Paths.config_dir(), "peers", peer <> ".key"])

  def key_path(peer, scope),
    do: Path.join([Ontic.Paths.config_dir(), "peers", "#{peer}.#{scope}.key"])

  @doc false
  def child_spec(opts) do
    %{id: {__MODULE__, Keyword.fetch!(opts, :name)}, start: {__MODULE__, :start_link, [opts]}}
  end

  @doc """
  Starts the process for the peer `opts[:name]`. `:callers` names the
  processes it reads config and the sandbox through in tests.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @doc "The process for the peer `name`, or nil."
  @spec whereis(String.t()) :: pid() | nil
  def whereis(name) do
    case Registry.lookup(Ontic.Runtime.Registry, key(name)) do
      [{pid, _}] -> pid
      [] -> nil
    end
  end

  @doc "The names of the peers that have a process."
  @spec running() :: [String.t()]
  def running do
    Registry.select(Ontic.Runtime.Registry, [
      {{{__MODULE__, scope(), :"$1"}, :_, :_}, [], [:"$1"]}
    ])
  end

  @doc "Reads the peer's key again and reconnects now."
  @spec retry(String.t()) :: :ok | :not_running
  def retry(name) do
    case whereis(name) do
      nil -> :not_running
      pid -> GenServer.cast(pid, :retry)
    end
  end

  @doc """
  Whether the peer `name` is out of reach for more than a moment. Its process goes on trying
  and sends what waits as soon as it is back, so nobody else has to. A machine that answers
  and only takes too long over its snapshot was heard of just now.
  """
  @spec away?(String.t()) :: boolean()
  def away?(name) do
    with true <- is_pid(whereis(name)),
         %{status: :offline} = peer <- Store.get(name) do
      heard = peer[:last_seen_at]
      heard == nil or DateTime.diff(DateTime.utc_now(), heard) > @away_s
    else
      _here_or_unknown -> false
    end
  end

  @doc "Asks the peer `name` in a minute again for what it holds for this machine."
  @spec ask_again(String.t()) :: :ok
  def ask_again(name) do
    if pid = whereis(name), do: GenServer.cast(pid, :pull_again)
    :ok
  end

  @doc """
  The Req request a short call to the peer `name` goes out on: its open
  channel, its key and this machine's name, with `retry: false`. Answers
  `{:error, :offline}` while the peer has no open channel.
  """
  @spec rpc(String.t()) :: {:ok, Req.Request.t()} | {:error, :offline}
  def rpc(name), do: open_request(name, :rpc)

  @doc """
  The Req request a long-lived stream from the peer `name` goes out on,
  such as a live thread's (`Ontic.Fleet.Remote.stream_thread/3`): the
  stream channel, which waits 45 s between chunks, else as `rpc/1`.
  """
  @spec stream(String.t()) :: {:ok, Req.Request.t()} | {:error, :offline}
  def stream(name), do: open_request(name, :stream)

  defp open_request(name, kind) do
    with pid when is_pid(pid) <- whereis(name),
         %Req.Request{} = req <- GenServer.call(pid, {:request, kind}, to_timeout(second: 2)) do
      # Here and not in the peer, which has no reader.
      {:ok, Req.Request.put_headers(req, Ontic.Stamp.headers())}
    else
      _none -> {:error, :offline}
    end
  catch
    :exit, _down -> {:error, :offline}
  end

  @doc """
  The domains a message search asks the peer for under `focus`:
  `"work"` under Work, `"personal"` under Personal, and nil under All,
  which asks for everything. A space asks for its domain's rows.
  """
  @spec snapshot_domains(OnticWeb.DomainFocus.focus()) :: String.t() | nil
  def snapshot_domains(:all), do: nil
  def snapshot_domains(focus) when focus in [:work, :personal], do: Atom.to_string(focus)

  # Spaces are this machine's own; a space asks for its domain's rows.
  def snapshot_domains({:space, _slug} = focus),
    do: focus |> OnticWeb.DomainFocus.wall() |> snapshot_domains()

  defp key(name), do: {__MODULE__, scope(), name}
  defp scope, do: Ontic.Env.async_owner() || :global

  ## Server

  @impl GenServer
  def init(opts) do
    # Registered here, after adopting the callers, so a test's peer sits
    # under that test's scope.
    Ontic.Env.adopt_callers(Keyword.get(opts, :callers, []))

    case Registry.register(Ontic.Runtime.Registry, key(Keyword.fetch!(opts, :name)), nil) do
      {:ok, _owner} -> init_state(opts)
      {:error, {:already_registered, _pid}} -> :ignore
    end
  end

  defp init_state(opts) do
    Process.flag(:trap_exit, true)
    Phoenix.PubSub.subscribe(Ontic.PubSub, Outbox.topic())
    Phoenix.PubSub.subscribe(Ontic.PubSub, OnticWeb.Restarting.topic())

    state = %{
      name: Keyword.fetch!(opts, :name),
      transport: Transport.impl(),
      handle: nil,
      key: nil,
      gen: 0,
      listener: nil,
      buffer: "",
      fetch: nil,
      # The timer of a read for steps alone, while nobody looks.
      steps: nil,
      # The last snapshot as it came, with its tag. What the store has can carry the owner's
      # taps already.
      last: nil,
      # What that snapshot left out, by the name of each page, so none is read twice.
      rest: %{},
      again?: false,
      opened?: false,
      online?: false,
      attempt: 0,
      grace: nil,
      timer: nil,
      stderr: "",
      failure: nil,
      database_gone: nil,
      database_hand: false,
      seen_at: nil,
      heard_at: nil,
      drain: nil,
      drain_more: [],
      answers: [],
      requests: %{},
      refusals: [],
      pins: nil,
      pins_sent: %{},
      drain_timer: nil,
      pull_timer: nil
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl GenServer
  def handle_continue(:connect, state), do: connect(state)

  @impl GenServer
  def handle_call({:request, _kind}, _from, %{handle: nil} = state), do: {:reply, nil, state}
  def handle_call({:request, kind}, _from, state), do: {:reply, request(state, kind), state}

  @impl GenServer
  def handle_cast(:pull_again, state), do: {:noreply, pull_again(state)}

  # A page that shows steps opened, so what waited is read.
  def handle_cast(:looked, state) do
    if state.steps, do: send(self(), :steps)
    {:noreply, state}
  end

  def handle_cast(:retry, state) do
    state = cancel(state, :timer)
    # A line comes back with a retry and can drop again before it was read once.
    state = if line?(state), do: state, else: cancel(state, :grace)
    connect(%{state | attempt: 0})
  end

  @impl GenServer
  # A timer cancelled after it fired leaves its message behind; the nil
  # field says to drop it.
  def handle_info(:reconnect, %{timer: nil} = state), do: {:noreply, state}
  def handle_info(:reconnect, state), do: connect(%{state | timer: nil})

  def handle_info(:retry_fetch, %{timer: nil} = state), do: {:noreply, state}

  def handle_info(:retry_fetch, state) do
    state = %{state | timer: nil}
    if state.handle, do: {:noreply, fetch(state)}, else: connect(state)
  end

  def handle_info(:grace_over, %{grace: nil} = state), do: {:noreply, state}

  def handle_info(:grace_over, state) do
    state = %{state | grace: nil}

    case state.failure do
      {kind, why} when not state.online? -> {:noreply, publish(state, kind, why)}
      _connected -> {:noreply, state}
    end
  end

  def handle_info({:fleet_stream, gen, data}, %{gen: gen} = state) do
    {read, rest} = Remote.parse_events(state.buffer <> data)
    events = Enum.map(read, &elem(&1, 0))
    state = %{state | buffer: rest, heard_at: DateTime.utc_now()}
    state = for {"ask", question} <- read, reduce: state, do: (state -> answer(state, question))
    state = for {"request", asked} <- read, reduce: state, do: (state -> serve(state, asked))
    state = for {"database", data} <- read, reduce: state, do: (state -> database(state, data))

    state =
      if Enum.any?(events, &(&1 in ["ready", "outbox"])), do: drain(state, :pull), else: state

    if "ready" in events, do: Restarting.back(state.name)
    if "restarting" in events, do: Restarting.said(state.name)
    if "artifacts" in events, do: artifacts_changed(state)
    if "tickets" in events, do: tickets_changed(state)
    state = for {"load", load} <- read, reduce: state, do: (state -> load(state, load))
    if "facts" in events and not line?(state), do: FactSync.told(state.name)
    if "ready" in events and not line?(state), do: FactSync.opened(state.name)
    if "copies" in events and not line?(state), do: Copies.Runner.told(state.name)
    if "ready" in events and not line?(state), do: Copies.Runner.opened(state.name)
    # Whatever changed before the stream opened went unheard. The snapshot comes first.
    state = %{state | opened?: state.opened? or "ready" in events}

    cond do
      "ready" in events -> {:noreply, state |> cancel(:timer) |> fetch()}
      # After a read that failed the next one waits its turn, whatever changes there.
      "invalidate" in events and state.timer == nil -> {:noreply, changed(state, read)}
      true -> {:noreply, state}
    end
  end

  def handle_info({:fleet_stream, _old_gen, _data}, state), do: {:noreply, state}

  def handle_info(:steps, %{steps: nil} = state), do: {:noreply, state}

  def handle_info(:steps, %{timer: timer, handle: handle} = state) do
    state = %{state | steps: nil}
    {:noreply, if(timer == nil and handle != nil, do: fetch(state), else: state)}
  end

  def handle_info({ref, result}, %{fetch: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    fetched(%{state | fetch: nil}, result)
  end

  def handle_info({:DOWN, ref, :process, _pid, why}, %{fetch: %Task{ref: ref}} = state),
    do: fetched(%{state | fetch: nil}, {:error, :slow, down(why)})

  def handle_info({ref, result}, %{drain: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    state = %{state | drain: nil}

    case result do
      :pull_failed -> {:noreply, state |> pull_again() |> drained(nil)}
      next_at -> {:noreply, drained(state, next_at)}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _why}, %{drain: %Task{ref: ref}} = state) do
    next_at = Outbox.next_retry_at(state.name)
    {:noreply, %{state | drain: nil} |> pull_again() |> drained(next_at)}
  end

  def handle_info({ref, sent}, %{pins: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, %{state | pins: nil, pins_sent: sent}}
  end

  def handle_info({:DOWN, ref, :process, _pid, why}, %{pins: %Task{ref: ref}} = state) do
    Logger.warning("Could not agree with #{state.name} on who leads: #{inspect(why)}")
    {:noreply, %{state | pins: nil}}
  end

  # A new focus asks the peer for its domains again, so a switch to All or
  # Personal brings the other domain's rows and Work drops them.
  def handle_info({:outbox_queued, name}, %{name: name} = state), do: {:noreply, push(state)}
  def handle_info({:outbox_queued, _other}, state), do: {:noreply, state}

  # This Ontic stops in order. Nothing waits for the answer.
  def handle_info({:restarting, _update?}, state) do
    if state.handle != nil and not line?(state) and
         Protocol.knows?(Store.get(state.name), :restarting) do
      req = request(state, :rpc)
      work(fn -> Req.post(req, url: "/peer/v1/restarting", json: %{}, receive_timeout: 1_000) end)
    end

    {:noreply, state}
  end

  def handle_info(:drain, %{drain_timer: nil} = state), do: {:noreply, state}
  def handle_info(:drain, state), do: {:noreply, push(%{state | drain_timer: nil})}

  def handle_info(:pull_again, %{pull_timer: nil} = state), do: {:noreply, state}
  def handle_info(:pull_again, state), do: {:noreply, drain(%{state | pull_timer: nil}, :pull)}

  def handle_info({:EXIT, pid, why}, %{listener: pid} = state) do
    state = %{state | listener: nil}

    case why do
      {:status, status} when status in [401, 403] ->
        {:noreply, failed(state, :auth_error, refused_line(state.name))}

      # The silence was its grace already.
      :silent ->
        {:noreply, failed(state, :offline, "#{state.name} stopped answering.")}

      _ended ->
        {:noreply, dropped(state)}
    end
  end

  def handle_info({:EXIT, pid, _why}, state),
    do:
      {:noreply,
       %{
         state
         | answers: List.delete(state.answers, pid),
           requests: Map.delete(state.requests, pid),
           refusals: List.delete(state.refusals, pid)
       }}

  def handle_info(message, %{handle: handle} = state) when handle != nil do
    case state.transport.handle_message(handle, message) do
      {:stderr, data} ->
        {:noreply, %{state | stderr: keep_tail(state.stderr <> data)}}

      {:down, _why} ->
        {:noreply, dropped(%{state | handle: nil})}

      :unknown ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    _ = drop_channel(state)

    # Switched off while it was online: nobody else would say that it is not any more, and
    # the messages for a machine that fetches its own would stay hidden from it.
    with %{enabled: false} <- Store.get(state.name),
         do: Store.update(state.name, &Map.merge(&1, %{status: :offline, database_gone: nil}))
  end

  # What came over the stream holds the key of the link, and so can a term that an error quotes. A
  # crash report says where it broke and nothing of it.
  @impl GenServer
  def format_status(status) do
    status
    |> Map.replace_lazy(:state, &Map.take(&1, [:name, :gen, :online?, :attempt]))
    |> Map.replace(:message, :left_out)
    |> Map.replace(:log, [])
    |> Map.replace_lazy(:reason, &where/1)
  end

  defp where({why, [{_module, _name, _args, _at} | _] = stack}) do
    stack =
      for {module, name, args, at} <- stack,
          do: {module, name, if(is_list(args), do: length(args), else: args), at}

    {kind_of(why), stack}
  end

  defp where(why), do: why

  defp kind_of(%{__exception__: true, __struct__: name}), do: name
  defp kind_of(why) when is_tuple(why) and tuple_size(why) > 0, do: elem(why, 0)
  defp kind_of(why), do: why

  ## Connecting

  defp connect(state) do
    state = drop_channel(state)
    state = %{state | gen: state.gen + 1, stderr: "", buffer: ""}

    case Store.get(state.name) do
      %{enabled: true} = peer ->
        state = %{state | transport: transport(peer)}

        with {:ok, key} <- read_key(state.name),
             {:ok, handle} <- state.transport.open(peer, state.gen) do
          state = %{state | handle: handle, key: key}
          {:noreply, %{state | listener: start_listener(state)}}
        else
          {:error, kind, why} -> {:noreply, failed(state, kind, why)}
        end

      _gone_or_off ->
        {:stop, :normal, state}
    end
  end

  defp transport(%{line: true}), do: Transport.Line
  defp transport(_peer), do: Transport.impl()

  defp line?(state), do: state.transport == Transport.Line

  defp read_key(name) do
    case File.read(key_path(name)) do
      {:ok, text} ->
        case String.trim(text) do
          "" -> {:error, :auth_error, "The key for #{name} on this machine is empty."}
          key -> {:ok, key}
        end

      {:error, _why} ->
        {:error, :auth_error, "This machine has no key for #{name} yet."}
    end
  end

  defp refused_line(name), do: "#{name} refused this machine's key."

  # The channel dropped: in the grace window when the peer was online,
  # else the failure shows now. Either way it reconnects after the backoff.
  defp dropped(state) do
    kind = Transport.classify(state.stderr)
    why = last_line(state.stderr) || "The connection to #{state.name} closed."
    was_online? = state.online?
    state = %{drop_channel(state) | online?: false}

    cond do
      kind == :auth_error ->
        failed(state, kind, why)

      was_online? and state.grace == nil ->
        grace = Process.send_after(self(), :grace_over, cfg(:grace_ms, @grace_ms))
        schedule(%{state | grace: grace, failure: {kind, why}, attempt: 0})

      true ->
        failed(state, kind, why)
    end
  end

  # A connect or read failed. Inside the grace window an offline failure
  # waits for the window to end; a refused key shows now.
  defp failed(state, kind, why) do
    state = %{drop_channel(state) | online?: false, failure: {kind, why}, database_gone: nil}

    state =
      if kind == :offline and state.grace != nil,
        do: state,
        else: state |> cancel(:grace) |> publish(kind, why)

    schedule(state)
  end

  defp schedule(state) do
    backoff = cfg(:backoff, @backoff)
    delay = Enum.at(backoff, min(state.attempt, length(backoff) - 1))
    state = cancel(state, :timer)
    %{state | timer: Process.send_after(self(), :reconnect, delay), attempt: state.attempt + 1}
  end

  defp cancel(state, field) do
    if ref = Map.fetch!(state, field), do: Process.cancel_timer(ref)
    Map.put(state, field, nil)
  end

  defp drop_channel(state) do
    state = cancel(state, :pull_timer)
    if state.listener, do: Process.unlink(state.listener) && Process.exit(state.listener, :kill)
    if state.fetch, do: Task.shutdown(state.fetch, :brutal_kill)
    # Their answers have no way back.
    for pid <- state.answers ++ state.refusals ++ Map.keys(state.requests),
        do: Process.exit(pid, :kill)

    if state.handle, do: state.transport.close(state.handle)
    # Wait briefly for an in-flight outbox drain to finish its DB queries cleanly
    # instead of killing it mid-checkout (which also kills the test sandbox owner).
    if state.drain, do: Task.yield(state.drain, 5_000) || Task.shutdown(state.drain, :brutal_kill)
    if state.pins, do: Task.yield(state.pins, 5_000) || Task.shutdown(state.pins, :brutal_kill)

    %{
      state
      | listener: nil,
        fetch: nil,
        drain: nil,
        drain_more: [],
        handle: nil,
        again?: false,
        answers: [],
        requests: %{},
        refusals: [],
        pins: nil
    }
  end

  ## The event stream

  defp start_listener(state) do
    req = request(state, :stream)
    params = events_params(state)
    owner = self()
    gen = state.gen
    callers = [owner | Process.get(:"$callers", [])]

    spawn_link(fn ->
      Process.put(:"$callers", callers)
      listen(req, owner, gen, params)
    end)
  end

  # The address of the Operator here, for a machine that cannot read the snapshot. Without a
  # database the stream opens all the same.
  defp operator_here(name) do
    if Ontic.Instances.may_write_here?(name),
      do: name |> Served.only_domain() |> Ontic.Messages.operator_for()
  rescue
    error ->
      Logger.warning("Could not tell #{name} of the Operator here: #{inspect(error)}")
      nil
  end

  # Which machine this is, for the same one, so that it can name this one to others
  # (`Ontic.Fleet.MachineNames`).
  defp id_here do
    Ontic.Instances.local!().id
  rescue
    _no_database -> nil
  end

  # That machine asks nothing over a stream that comes over its own.
  defp events_params(state) do
    if line?(state),
      do: [load: 1, line: 1],
      else: [
        load: 1,
        asks: asks(state.name),
        operator: operator_here(state.name),
        id: id_here(),
        protocol: Protocol.version()
      ]
  end

  # With "May connect here" off the owner's pages there reach nothing here, so no group is named.
  defp asks(name) do
    groups = if Ontic.Instances.may_call_here?(name), do: LineRoutes.groups(), else: []
    Enum.join(Line.kinds() ++ groups, ",")
  end

  defp listen(req, owner, gen, params) do
    into = fn {:data, data}, acc ->
      send(owner, {:fleet_stream, gen, data})
      {:cont, acc}
    end

    silent_ms = cfg(:silent_ms, @silent_ms)

    opts = [
      url: "/peer/v1/events",
      params: params,
      into: into,
      receive_timeout: silent_ms
    ]

    case Req.get(req, opts) do
      {:ok, %Req.Response{status: 200}} -> exit(:ended)
      {:ok, %Req.Response{status: status}} -> exit({:status, status})
      {:error, %{reason: :timeout}} -> exit(:silent)
      {:error, exception} -> exit({:error, Exception.message(exception)})
    end
  end

  ## Its questions

  # A process of its own reads and answers, so this one goes on. Past the limit the asking
  # machine hears so at once.
  defp answer(%{answers: answers} = state, %{"id" => id}) when length(answers) >= @max_answers do
    refusing(state, fn ->
      Logger.warning("#{state.name} asks too much at once. One question was refused.")

      busy =
        "#{Ontic.Instances.name()} answers too many questions at once. Ask again in a moment."

      send_answer(state, id, fn -> Line.refuse(busy) end)
    end)
  end

  defp answer(state, %{"id" => id} = question) when is_binary(id) do
    name = state.name
    pid = send_answer(state, id, fn -> in_time(fn -> Line.answer(name, question) end) end)
    %{state | answers: [pid | state.answers]}
  end

  defp answer(state, _unreadable), do: state

  # A request of its owner. A process of its own runs it, and past the limit it hears so at once.
  defp serve(state, %{"id" => id, "path" => path} = asked)
       when is_binary(id) and is_binary(path) do
    kind = if LineRoutes.stream?(path), do: :stream, else: :read
    running = Enum.count(state.requests, fn {_pid, other} -> other == kind end)
    %{name: name} = state
    req = request(state, :rpc)

    if running < @max_requests[kind] do
      pid = work(fn -> LineRequest.run(req, name, asked) end)
      %{state | requests: Map.put(state.requests, pid, kind)}
    else
      busy = "#{Ontic.Instances.name()} is busy. Try again in a moment."
      refusing(state, fn -> work(fn -> LineRequest.refuse(req, asked, 503, busy) end) end)
    end
  end

  defp serve(state, _unreadable), do: state

  defp refusing(%{refusals: refusals} = state, _start) when length(refusals) >= @max_refusals,
    do: state

  defp refusing(state, start), do: %{state | refusals: [start.() | state.refusals]}

  defp work(fun) do
    callers = [self() | Process.get(:"$callers", [])]

    spawn_link(fn ->
      Process.put(:"$callers", callers)
      fun.()
    end)
  end

  defp send_answer(state, id, read) do
    req = request(state, :rpc)

    work(fn ->
      {status, body} = read.()

      Req.post(req,
        url: "/peer/v1/answers/" <> URI.encode(id, &URI.char_unreserved?/1),
        json: %{status: status, body: Jason.Fragment.new(body)}
      )
    end)
  end

  # A read that hangs or crashes ends here, in words, and gives its place to the next question.
  defp in_time(read) do
    Process.flag(:trap_exit, true)
    task = Task.async(read)

    case Task.yield(task, cfg(:answer_ms, @answer_ms)) || Task.shutdown(task, :brutal_kill) do
      {:ok, answer} -> answer
      _late_or_crashed -> Line.refuse("#{Ontic.Instances.name()} could not read that in time.")
    end
  end

  ## The snapshot

  # The steps of a worker there alone can wait while no page here shows them.
  defp changed(state, read) do
    steps? = Enum.all?(for({"invalidate", data} <- read, do: data["step"] == true))

    cond do
      not steps? or looked_at?() -> fetch(state)
      state.steps -> state
      true -> %{state | steps: Process.send_after(self(), :steps, cfg(:steps_ms, @steps_ms))}
    end
  end

  defp fetch(%{fetch: nil} = state) do
    state = cancel(state, :steps)
    req = request(state, :rpc)
    etag = with {etag, _snapshot} <- state.last, do: etag
    %{rest: rest, name: name} = state
    %{state | fetch: Task.async(fn -> get_whole(req, etag, rest, name) end), again?: false}
  end

  defp fetch(state), do: %{state | again?: true}

  # The snapshot with what it left out. In place of a page that does not come it keeps what was
  # shown before. What is still missing stays counted under `truncated`, and the next read asks for
  # all again.
  defp get_whole(req, etag, had, name) do
    with {:ok, snapshot, etag} <- get_snapshot(req, etag) do
      named = SnapshotRest.named(snapshot)
      until = System.monotonic_time(:millisecond) + @snapshot_ms

      rest =
        for page <- named,
            left = until - System.monotonic_time(:millisecond),
            %{} = rows <- [had[page] || (left > 0 && get_rest(req, page, left))],
            into: %{},
            do: {page, rows}

      whole = SnapshotRest.put(snapshot, for(page <- named, rows = rest[page], do: rows))

      if map_size(rest) == length(named),
        do: {:ok, whole, etag, rest},
        else: {:ok, SnapshotRest.keep(whole, Store.get(name)[:snapshot]), nil, rest}
    end
  end

  defp get_rest(req, name, wait_ms) do
    max = SnapshotRest.page_max()

    with {:ok, %Req.Response{status: 200, body: body}} when byte_size(body) <= max <-
           Req.get(req,
             url: "/peer/v1/snapshot/rest/" <> URI.encode(name, &URI.char_unreserved?/1),
             params: [shared: 1, older: 1],
             receive_timeout: wait_ms
           ),
         {:ok, %{} = page} <- Jason.decode(body) do
      page
    else
      _gone_or_late -> nil
    end
  end

  @doc false
  # One snapshot read: the decoded map with its tag, that it is still the one with `etag`,
  # or why it failed.
  def get_snapshot(req, etag \\ nil) do
    req = if etag, do: Req.Request.put_header(req, "if-none-match", etag), else: req

    # This Ontic knows a row of a project shared with it (ontic.access.req.shared_project).
    case Req.get(req,
           url: "/peer/v1/snapshot",
           params: [shared: 1, polls: 1, older: 1],
           receive_timeout: @snapshot_ms
         ) do
      {:ok, %Req.Response{status: 200, body: body}} when byte_size(body) > @snapshot_max ->
        {:error, :degraded,
         "Its snapshot is #{div(byte_size(body), 1024)} KiB, over the #{div(@snapshot_max, 1024)} KiB Ontic reads."}

      {:ok, %Req.Response{status: 200, body: body} = response} ->
        case Jason.decode(body) do
          {:ok, %{} = snapshot} -> {:ok, snapshot, header(response, "etag")}
          _other -> {:error, :degraded, "It sent a snapshot Ontic could not read."}
        end

      {:ok, %Req.Response{status: 304} = response} when etag != nil ->
        case Jason.decode(header(response, "x-ontic-now") || "{}") do
          {:ok, %{} = now} -> {:same, Map.take(now, ["polls" | moving()])}
          _other -> {:same, %{}}
        end

      {:ok, %Req.Response{status: status}} when status in [401, 403] ->
        {:error, :auth_error, :refused}

      {:ok, response} ->
        {:error, :degraded, Answer.words(response)}

      {:error, %Req.TransportError{reason: :timeout} = exception} ->
        {:error, :slow, down(exception)}

      {:error, %Req.DecompressError{}} ->
        {:error, :degraded, "It sent a snapshot Ontic could not read."}

      {:error, exception} ->
        {:error, :down, down(exception)}
    end
  end

  # An older Ontic sends no tag.
  defp header(response, name), do: response |> Req.Response.get_header(name) |> List.first()

  defp down(why), do: "Its Ontic could not be read: #{Ontic.Reason.connection(why)}."

  defp fetched(state, {:ok, snapshot, etag, rest}) do
    snapshot = if line?(state), do: without_acts(snapshot), else: snapshot
    fetched(%{state | rest: rest}, snapshot, etag, false)
  end

  defp fetched(%{last: {etag, snapshot}} = state, {:same, now}) do
    {polls, now} = Map.pop(now, "polls")
    fetched(state, snapshot |> Map.merge(now) |> SnapshotPolls.put(polls), etag, true)
  end

  # Only this read failed. The open stream shows that the machine is there, and says when it
  # is not (`listen/3`), so its rows and its calls stay and the read runs again.
  defp fetched(%{online?: true} = state, {:error, :slow, why}) do
    Logger.warning("Kept the last snapshot of #{state.name}. #{why}")
    {:noreply, schedule_fetch(state)}
  end

  defp fetched(%{grace: grace, database_gone: nil} = state, {:error, :slow, why})
       when grace != nil,
       do: {:noreply, schedule_fetch(%{state | failure: {:degraded, why}})}

  defp fetched(state, {:error, :slow, why}), do: fetched(state, {:error, :degraded, why})

  defp fetched(state, {:error, :degraded, why}) do
    why = if state.database_gone, do: elem(state.failure, 1), else: why

    state =
      %{state | online?: false, failure: {:degraded, why}}
      |> publish(:degraded, why)
      |> schedule_fetch()

    {:noreply, state}
  end

  defp fetched(state, {:error, :auth_error, _refused}),
    do: {:noreply, failed(state, :auth_error, refused_line(state.name))}

  defp fetched(state, {:error, :down, why}),
    do: {:noreply, dropped(%{state | stderr: keep_tail(state.stderr <> "\n" <> why)})}

  defp fetched(state, snapshot, etag, same?) do
    was_online? = state.online?
    # Nothing new for a page, unless a tap here changed what the store has.
    told? = same? and was_online? and still?(Store.get(state.name), snapshot)
    state = %{state | last: etag && {etag, snapshot}}

    state =
      %{state | online?: true, attempt: 0, failure: nil, database_gone: nil}
      |> cancel(:grace)
      |> cancel(:timer)

    now = DateTime.utc_now()
    state = %{state | heard_at: now}

    Store.update(state.name, fn peer ->
      Map.merge(peer, %{
        status: :online,
        snapshot: snapshot,
        error: nil,
        database_gone: nil,
        failed_at: nil,
        last_seen_at: now
      })
    end)

    Ontic.Fleet.RemoteNotify.on_snapshot(state.name, snapshot)
    state = state |> agree(snapshot) |> seen(now)
    state = if told?, do: state, else: announce(state, :snapshot)
    state = back_online(state, was_online?)
    if state.opened?, do: artifacts_changed(state)
    if state.opened?, do: tickets_changed(state)
    state = %{state | opened?: false}
    if state.again?, do: {:noreply, fetch(state)}, else: {:noreply, state}
  end

  # Its line carries reads alone, so no page here offers what it would take from a tap.
  defp without_acts(%{"capabilities" => %{} = can} = snapshot),
    do: %{snapshot | "capabilities" => Map.drop(can, @acts)}

  defp without_acts(snapshot), do: snapshot

  defp still?(%{status: :online, snapshot: %{} = kept}, snapshot),
    do: settled(kept) == settled(snapshot)

  defp still?(_peer, _snapshot), do: false

  defp settled(snapshot), do: snapshot |> Map.drop(moving()) |> SnapshotPolls.quiet()

  # Its load alone. Before the first snapshot there is nothing to put it in.
  defp load(state, %{} = load) do
    load = Map.take(load, ~w(host_load capacity telemetry))
    put = &(&1 && Map.merge(&1, load))
    Store.update(state.name, fn peer -> Map.update(peer, :snapshot, nil, put) end)
    last = with {etag, snapshot} <- state.last, do: {etag, put.(snapshot)}
    announce(%{state | last: last}, :load)
  end

  defp load(state, _unreadable), do: state

  defp schedule_fetch(state) do
    backoff = cfg(:backoff, @backoff)
    delay = Enum.at(backoff, min(state.attempt, length(backoff) - 1))
    state = cancel(state, :timer)
    %{state | timer: Process.send_after(self(), :retry_fetch, delay), attempt: state.attempt + 1}
  end

  # That machine runs and its database does not answer, or does again. What it has shown so
  # far stays, and the read after this one says how it goes on.
  defp database(state, %{"gone_since" => since} = said) when is_binary(since) do
    case DateTime.from_iso8601(since) do
      {:ok, since, _offset} ->
        why = Answer.database(state.name)
        state = %{state | online?: false, database_gone: since, failure: {:degraded, why}}
        publish(%{state | database_hand: said["needs_hand"] == true}, :degraded, why)

      _unreadable ->
        state
    end
  end

  defp database(state, _back), do: %{state | database_gone: nil, attempt: 0}

  # Which machine leads each project. It can call the other machine, which this process may
  # not do itself, and the next snapshot starts it again.
  defp agree(%{pins: nil} = state, snapshot) do
    if not line?(state) and LeadPin.sync?(snapshot) do
      %{name: name, pins_sent: sent} = state
      %{state | pins: Task.async(fn -> LeadPin.sync(name, sent) end)}
    else
      state
    end
  end

  defp agree(state, _snapshot), do: state

  # instances.last_seen_at, written at most every 5 minutes.
  defp seen(state, now) do
    mono = System.monotonic_time(:millisecond)

    if state.seen_at == nil or mono - state.seen_at >= cfg(:seen_every_ms, @seen_every_ms) do
      try do
        Repo.update_all(from(i in Instance, where: i.name == ^state.name and not i.self),
          set: [last_seen_at: now]
        )
      rescue
        error -> Logger.warning("Could not note when #{state.name} was seen: #{inspect(error)}")
      end

      %{state | seen_at: mono}
    else
      state
    end
  end

  ## The outbox

  # Back online, every message queued here for the peer is due now.
  defp back_online(state, true), do: state

  defp back_online(state, false) do
    Outbox.wake!(state.name)
    push(state)
  end

  defp push(%{online?: true} = state), do: drain(state, :push)
  defp push(state), do: state

  # One drain at a time: a push or pull asked for while one runs goes after it.
  defp drain(%{handle: nil} = state, _kind), do: state
  defp drain(%{transport: Transport.Line} = state, _kind), do: state

  defp drain(%{drain: nil} = state, kind) do
    name = state.name
    req = if kind == :pull, do: request(state, :rpc)
    %{state | drain: Task.async(fn -> drain_outbox(name, kind, req) end)}
  end

  defp drain(state, kind), do: %{state | drain_more: Enum.uniq(state.drain_more ++ [kind])}

  defp drain_outbox(name, :push, _req) do
    with :busy <- Outbox.push(name), do: DateTime.add(DateTime.utc_now(), @busy_ms, :millisecond)
  end

  defp drain_outbox(name, :pull, req) do
    case Outbox.pull(name, req) do
      :ok ->
        nil

      {:error, why} ->
        Logger.warning("Could not take messages from #{name}: #{why}")
        :pull_failed
    end
  end

  # Nothing tells this machine that a pull failed on the way, so it asks again
  # by itself. A new channel pulls when its stream opens and needs no timer.
  defp pull_again(state) do
    state = cancel(state, :pull_timer)
    wait = cfg(:pull_again_ms, @pull_again_ms)
    %{state | pull_timer: Process.send_after(self(), :pull_again, wait)}
  end

  defp drained(state, next_at) do
    state = retry_at(state, next_at)

    case state.drain_more do
      [] -> state
      [:push | rest] -> push(%{state | drain_more: rest})
      [kind | rest] -> drain(%{state | drain_more: rest}, kind)
    end
  end

  defp retry_at(state, %DateTime{} = at) do
    state = cancel(state, :drain_timer)
    wait = max(DateTime.diff(at, DateTime.utc_now(), :millisecond), 1_000)
    %{state | drain_timer: Process.send_after(self(), :drain, wait)}
  end

  defp retry_at(state, _none), do: state

  ## The store and the topic

  defp publish(state, status, why) do
    before = Store.get(state.name)
    now = DateTime.utc_now()

    Store.update(state.name, fn peer ->
      Map.merge(peer, %{
        status: status,
        error: why,
        database_gone: state.database_gone,
        database_hand: state.database_gone != nil and state.database_hand,
        last_seen_at: state.heard_at || peer[:last_seen_at],
        failed_at: if(status == :online, do: nil, else: peer[:failed_at] || now)
      })
    end)

    shown = [:status, :error, :database_gone, :database_hand]

    if before && Map.take(before, shown) != Map.take(Store.get(state.name) || %{}, shown),
      do: announce(state, :status),
      else: state
  end

  defp artifacts_changed(state) do
    message = {:linked_artifacts_changed, state.name}
    Phoenix.PubSub.broadcast(Ontic.PubSub, artifacts_topic(), message)
  end

  defp tickets_changed(state) do
    message = {:linked_tickets_changed, state.name}
    Phoenix.PubSub.broadcast(Ontic.PubSub, tickets_topic(), message)
  end

  defp announce(state, kind) do
    Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:fleet_changed, state.name, kind})
    state
  end

  defp request(state, kind) do
    [
      base_url: "http://127.0.0.1",
      retry: false,
      decode_body: false,
      compressed: true,
      headers: [
        {"authorization", "Bearer " <> state.key},
        {"x-ontic-peer", Ontic.Instances.name()}
        | Served.headers(state.name)
      ]
    ]
    |> Keyword.merge(Ontic.Env.get(:req_options, []))
    |> Keyword.merge(state.transport.req_options(state.handle, kind))
    |> Req.new()
    |> Req.Request.put_private(:ontic_fleet, {self(), state.gen})
    |> WholeAnswer.limit(state.name)
    |> Answer.to(state.name)
  end

  defp keep_tail(text) when byte_size(text) > @stderr_max,
    do: binary_part(text, byte_size(text) - @stderr_max, @stderr_max)

  defp keep_tail(text), do: text

  defp last_line(text) do
    case String.split(text, ~r/\R/, trim: true) do
      [] -> nil
      lines -> lines |> List.last() |> String.trim()
    end
  end

  defp cfg(key, default), do: Keyword.get(Ontic.Env.get(Ontic.Fleet, []), key, default)
end
