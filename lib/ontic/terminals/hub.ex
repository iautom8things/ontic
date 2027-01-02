defmodule Ontic.Terminals.Hub do
  @moduledoc """
  Brings one terminal to everybody who watches it, and their input back. It is the one sink of the
  terminal at its backend. It starts with the first viewer and ends a minute after the last one
  left. The program runs on without it.

  ## What a viewer gets

  A viewer is a process that called `join/2`. It gets `{:terminal, event}`:

    * `{:seed_start, {cols, rows}}`, `{:output, bytes}` and `:seed_end` - the screen as it is, to
      draw on an emptied terminal. Output follows.
    * `{:output, bytes}` - what came after
    * `{:size, cols, rows, owner}`
    * `{:state, map}` - what stands around the screen (`t:state/0`), when it changed
    * `{:staged, %{id: id, command: text, by: name, why: text | nil} | nil}` - a command an agent
      proposes, which waits for the owner, or that none waits any more. `why` says why it did not
      run when the owner said so: the shell has to stand idle at its prompt
    * `{:keyboard, :owner | :agent}` - who types, in a terminal an agent opened
    * `{:closed, :exited | :gone | :slow}` - the last one

  ## Two at one keyboard

  In a terminal an agent opened, whatever the owner types takes the keyboard. The agent types
  again once they gave it back (`hand_back/1`), or once this process ended since nobody watched.
  An Enter of theirs within a second of the agent's typing only takes the keyboard: it was meant
  for the screen they saw before. What an agent wants is checked here once more, in the process
  that types it, so no key and no prompt comes between the check and the typing.

  ## Commands of Ontic

  A command that the owner runs from a page (`run/2`, `answer/3`) or an agent runs is followed to its
  end. `{:terminal_ran, key, %{terminal: id, run: run, code: code, ms: ms}}` then goes to
  `Ontic.Terminals.topic/0`. The code comes from the marks of the shell alone
  (`Ontic.Terminals.ShellMarks`). It is nil when there are none, or when it could belong to
  something the owner typed. The end is then the second look in a row at an idle prompt.

  ## Output

  The first output after a pause goes out at once, so a typed letter shows without delay. What
  follows within 8 ms goes out together, or as soon as it is 64 KiB.

  A viewer says with `ack/3` how much it has drawn. One that is 512 KiB behind gets nothing more
  until it has drawn all it got, and then a fresh seed. So a long output costs a slow phone the
  middle of it, and never holds up the program or another viewer. One that has not caught up
  after 10 seconds is let go.
  """
  use GenServer, restart: :temporary

  require Logger

  alias Ontic.Jobs.ProposalEnded
  alias Ontic.Terminals
  alias Ontic.Terminals.{Backend, CrashReport, InputChunker, Policy, QueryFilter, ShellMarks}

  @type state :: %{
          access: :private | :read | :type,
          foreground: String.t() | nil,
          idle: boolean() | nil,
          hidden_input: boolean(),
          viewers: pos_integer()
        }

  @typedoc "`:replaced` when another command took its place beside the terminal before it ran."
  @type proposal :: %{
          id: String.t(),
          command: String.t(),
          state: :waits | :dismissed | :replaced | :runs | :ended,
          code: 0..255 | nil,
          session: Ecto.UUID.t(),
          read?: boolean()
        }

  @typedoc "The agent that proposes, and the session it does so in, which hears of the end."
  @type proposer :: %{id: Ecto.UUID.t(), session: Ecto.UUID.t()}

  @flush_ms 8
  @flush_bytes 64 * 1024
  @credit 512 * 1024
  @seed_bytes 256 * 1024
  @idle_ms 60_000
  @slow_ms 10_000
  # So long after output or input the program has settled, and its prompt can be looked at.
  @look_ms 250
  @look_old_ms 500
  @last_word_ms 1_000
  @late_enter_ms 1_000
  # A new shell takes a moment until it stands at its prompt.
  @prompt_ms 2_000
  @prompt_every 50
  # So long the first mark of a command can take in a shell that sent marks before.
  @mark_ms 5_000
  # A command right after an Enter of the owner could take the code of theirs.
  @own_enter_ms 1_000
  @not_idle "A program runs in the terminal. Run it once the prompt is back."
  # What a terminal says by itself when its window gets or loses the focus.
  @not_typed [{:bytes, "\e[I"}, {:bytes, "\e[O"}]
  @owner_types "The owner has the keyboard of this terminal. Read it, or wait until they give it back."

  ## For viewers

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:name])

  @doc "Makes `viewer` a viewer of the terminal `id`. It leaves when it exits."
  @spec join(Ecto.UUID.t(), pid()) :: {:ok, pid()} | {:error, term()}
  def join(id, viewer \\ self()) do
    with {:ok, hub} <- Terminals.Supervisor.hub(id),
         :ok <- GenServer.call(hub, {:join, viewer}, 15_000),
         do: {:ok, hub}
  catch
    # It ended in between, since the program did or nobody watched for a minute.
    :exit, _ -> {:error, :gone}
  end

  @doc "Says that `viewer` has drawn `bytes` more bytes."
  @spec ack(pid(), pos_integer(), pid()) :: :ok
  def ack(hub, bytes, viewer \\ self()), do: GenServer.cast(hub, {:ack, viewer, bytes})

  @doc "Sends what the owner typed or pasted."
  @spec input(pid(), Backend.input()) :: :ok
  def input(hub, input), do: GenServer.cast(hub, {:input, input})

  @doc "Tells the viewers of the terminal `id` when its row changed. Without a Hub nobody watches."
  @spec look_again(Ecto.UUID.t()) :: :ok
  def look_again(id) do
    with pid when is_pid(pid) <- Terminals.Supervisor.whereis(id), do: send(pid, :look)
    :ok
  end

  @doc """
  Types for an agent: a command, which runs in the folder `cwd`, or keys. Answers why not when a
  wall stands in between (`Ontic.Terminals.Policy`) or the owner has the keyboard. `tell` gets
  `{tell, {:ran, code}}` when the command has ended.
  """
  @spec agent(
          Ecto.UUID.t(),
          {:run, String.t(), String.t()} | {:send, [Backend.key()]},
          boolean(),
          reference() | nil
        ) :: :ok | {:error, String.t() | :gone | :unavailable}
  def agent(id, act, run_free?, tell \\ nil), do: ask(id, {:agent, act, run_free?, tell})

  @doc """
  Runs a command of the owner at the idle prompt, for which it waits up to 2 seconds. The id it
  answers is the `run` of the message about its end.
  """
  @spec run(Ecto.UUID.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def run(id, command), do: run(id, command, now() + @prompt_ms)

  defp run(id, command, until) do
    case ask(id, {:run, command}) do
      :busy ->
        if now() < until do
          Process.sleep(@prompt_every)
          run(id, command, until)
        else
          {:error, @not_idle}
        end

      answer ->
        answer
    end
  end

  @doc """
  Puts a proposed command beside the terminal, in place of one that waits there. Its id is also the
  `run` of the message about its end, once the owner ran it. `agent` is told of that end
  (`Ontic.Jobs.ProposalEnded`).
  """
  @spec stage(Ecto.UUID.t(), String.t(), String.t(), proposer() | nil) ::
          {:ok, String.t()} | {:error, term()}
  def stage(id, command, by, agent \\ nil), do: ask(id, {:stage, command, by, agent})

  @doc """
  What became of the last command that the agent with the id `agent` proposed in the terminal `id`,
  or nil. An end that is answered here counts as read.
  It starts no Hub, and the one that took the proposal stays for the answer.
  """
  @spec proposed(Ecto.UUID.t(), String.t()) :: proposal() | nil
  def proposed(id, agent), do: ask_running(id, {:proposed, agent})

  @doc "Whether the agent that proposed the command `run` has read its end."
  @spec read?(Ecto.UUID.t(), String.t()) :: boolean()
  def read?(id, run), do: ask_running(id, {:read?, run}) || false

  @doc "The proposed command that ran as `run` and has ended, or nil when its Hub is gone."
  @spec ended_command(Ecto.UUID.t(), String.t()) :: String.t() | nil
  def ended_command(id, run), do: ask_running(id, {:ended_command, run})

  @doc """
  What a page that lists terminal `id` needs of its Hub: the `proposal` of an agent's that waits,
  and `idle` as its viewers heard it last, nil without one. It starts no Hub, since nothing waits
  where none runs.
  """
  @spec around(Ecto.UUID.t()) :: %{proposal: %{command: String.t()} | nil, idle: boolean() | nil}
  def around(id), do: ask_running(id, :around) || %{proposal: nil, idle: nil}

  @doc "Of terminals, each with its `around/1`, the commands of agents that wait for the owner."
  @spec waits([{Terminals.Terminal.t(), map()}]) :: [map()]
  def waits(read) do
    for {%{id: id, title: title}, %{proposal: %{command: command}}} <- read,
        do: %{id: id, title: title, command: command}
  end

  @doc "The owner's answer to the proposed command `staged`. One that waits no more does nothing."
  @spec answer(pid(), String.t(), :run | :dismiss) :: :ok
  def answer(hub, staged, answer), do: GenServer.cast(hub, {:answer, staged, answer})

  @doc "The owner takes the keyboard from the agent without typing."
  @spec take_over(pid()) :: :ok
  def take_over(hub), do: GenServer.cast(hub, :take_over)

  @doc "The owner gives the keyboard back to the agent."
  @spec hand_back(pid()) :: :ok
  def hand_back(hub), do: GenServer.cast(hub, :hand_back)

  # Without a Hub nothing is known, and none starts for the question.
  defp ask_running(id, message) do
    with hub when is_pid(hub) <- Terminals.Supervisor.whereis(id),
         do: GenServer.call(hub, message, 15_000)
  catch
    :exit, _ended -> nil
  end

  defp ask(id, message) do
    with {:ok, hub} <- Terminals.Supervisor.hub(id), do: GenServer.call(hub, message, 15_000)
  catch
    :exit, {:timeout, _} -> {:error, :unavailable}
    :exit, _ended -> {:error, :gone}
  end

  @doc "Asks for a size (`c:Ontic.Terminals.Backend.resize/3`)."
  @spec resize(pid(), Backend.size(), :request | :take) :: :ok
  def resize(hub, size, mode), do: GenServer.cast(hub, {:resize, size, mode})

  ## The process

  @impl true
  def init(opts) do
    Ontic.Env.adopt_callers(opts[:callers])

    with %{} = terminal <- Terminals.get(opts[:id]) || {:error, :gone},
         {:ok, backend} <- Terminals.backend(terminal),
         {:ok, conn} <- backend.open(terminal.backend_ref, self()) do
      {:ok,
       %{
         id: terminal.id,
         key: Terminals.key(terminal),
         ref: terminal.backend_ref,
         backend: backend,
         conn: conn,
         filter: QueryFilter.new(),
         # The start of a mark, whether this shell sends any, the command that runs, when output
         # came last and when the owner last pressed Enter.
         held: "",
         marks?: false,
         run: nil,
         output_at: nil,
         enter_at: nil,
         # Output that waits for the next flush, and whether one is due.
         waiting: [],
         waiting_bytes: 0,
         flush: nil,
         look: nil,
         look_again?: false,
         looked_at: nil,
         state: nil,
         # Whether something was typed since the last look.
         typed: false,
         # Whether a seed is on its way.
         asked: false,
         viewers: %{},
         # The proposed command, whether the owner has the keyboard, and when an agent typed last.
         staged: nil,
         # What each agent proposed last, by its id.
         proposals: %{},
         # The proposed commands that have ended, by the id of their run.
         ended_commands: %{},
         owner?: false,
         agent_at: nil,
         idle: idle()
       }}
    else
      {:error, why} ->
        # The program ended while nobody watched, so nobody heard its code.
        if why == :gone, do: Terminals.closed(opts[:id], nil)
        {:stop, {:shutdown, why}}
    end
  end

  @impl true
  def handle_call({:join, viewer}, _from, state) do
    if state.idle, do: Process.cancel_timer(state.idle)
    state = forget(state, viewer)

    joined = %{monitor: Process.monitor(viewer), owes: 0, at: :waiting}
    {:reply, :ok, ask_seed(put_in(%{state | idle: nil}.viewers[viewer], joined))}
  end

  def handle_call({:agent, act, run_free?, tell}, _from, state) do
    with false <- state.owner?,
         %{} = terminal <- Terminals.get(state.id),
         {:ok, facts} <- state.backend.facts(state.ref),
         :allow <- Policy.decide(act_kind(act), terminal, facts, run_free?),
         :ok <- same_folder(act, facts),
         :ok <- type(act, state) do
      state = %{state | agent_at: now()}

      state =
        case act do
          {:run, command, _cwd} -> follow(state, Ecto.UUID.generate(), command, tell)
          _keys -> state
        end

      {:reply, :ok, look_soon(state)}
    else
      true -> {:reply, {:error, @owner_types}, state}
      nil -> {:reply, {:error, :gone}, state}
      :propose -> {:reply, {:error, "You can only propose a command here."}, state}
      {:deny, why} -> {:reply, {:error, why}, state}
      {:error, _why} = error -> {:reply, error, state}
    end
  end

  def handle_call({:stage, command, by, agent}, _from, state) do
    id = Ecto.UUID.generate()
    state = if state.staged, do: became(state, state.staged.id, %{state: :replaced}), else: state
    state = stage_now(state, %{id: id, command: command, by: by, why: nil})
    {:reply, {:ok, id}, if(agent, do: proposes(state, agent, id, command), else: state)}
  end

  def handle_call({:proposed, agent}, _from, state) do
    case state.proposals[agent] do
      %{id: id, state: :ended} = proposal ->
        {:reply, proposal, became(state, id, %{read?: true})}

      proposal ->
        {:reply, proposal, state}
    end
  end

  def handle_call({:read?, run}, _from, state),
    do: {:reply, match?(%{read?: true}, proposal(state, run)), state}

  def handle_call({:ended_command, run}, _from, state),
    do: {:reply, state.ended_commands[run], state}

  def handle_call(:around, _from, %{staged: staged} = state) do
    idle = if state.viewers != %{} and state.state, do: state.state.idle
    waits = if staged && proposal(state, staged.id), do: staged
    {:reply, %{proposal: waits, idle: idle}, state}
  end

  def handle_call({:run, command}, _from, state) do
    id = Ecto.UUID.generate()

    case run_now(state, id, command) do
      {:ok, state} -> {:reply, {:ok, id}, state}
      :busy -> {:reply, :busy, state}
      :no -> {:reply, {:error, @not_idle}, state}
    end
  end

  @impl true
  def handle_cast({:ack, viewer, bytes}, state) do
    case state.viewers do
      %{^viewer => %{at: at, owes: owes} = joined} ->
        owes = max(owes - bytes, 0)
        # It has drawn all it got, so it can begin again.
        behind? = match?({:behind, _since}, at) and owes == 0
        joined = %{joined | owes: owes, at: if(behind?, do: :waiting, else: at)}
        state = put_in(state.viewers[viewer], joined)
        {:noreply, if(behind?, do: ask_seed(state), else: state)}

      _left ->
        {:noreply, state}
    end
  end

  def handle_cast({:input, input}, state) do
    late? =
      (input == {:bytes, "\r"} and state.agent_at) && now() - state.agent_at < @late_enter_ms

    state = if input in @not_typed, do: state, else: take_keyboard(state)
    {:noreply, if(late?, do: state, else: owner_types(state, input))}
  end

  def handle_cast({:answer, id, :dismiss}, %{staged: %{id: id}} = state),
    do: {:noreply, state |> stage_now(nil) |> became(id, %{state: :dismissed})}

  def handle_cast({:answer, id, :run}, %{staged: %{id: id} = staged} = state) do
    case run_now(state, id, staged.command) do
      # The agent can propose another one while this one runs, so the run knows whom to tell.
      {:ok, state} ->
        state = put_in(state.run.proposal, proposal(state, id))
        {:noreply, state |> stage_now(nil) |> became(id, %{state: :runs})}

      _not_at_its_prompt ->
        {:noreply, stage_now(state, %{staged | why: @not_idle})}
    end
  end

  def handle_cast({:answer, _another, _answer}, state), do: {:noreply, state}

  def handle_cast(:take_over, state), do: {:noreply, take_keyboard(state)}

  def handle_cast(:hand_back, state) do
    if state.owner?, do: tell_all(state, {:keyboard, :agent})
    {:noreply, %{state | owner?: false}}
  end

  def handle_cast({:resize, size, mode}, state) do
    state.backend.resize(state.conn, size, mode)
    {:noreply, state}
  end

  @impl true
  def handle_info({:terminal_bytes, bytes}, state), do: {:noreply, take(state, bytes)}

  def handle_info({:terminal_seed, answer}, %{asked: true} = state),
    do: {:noreply, seed(flush(%{state | asked: false}), answer)}

  # The backend could not tell where the one before belonged, so everybody begins again.
  def handle_info({:terminal_seed, {:ok, _} = answer}, state) do
    again = fn
      {viewer, %{at: :live} = joined} -> {viewer, %{joined | at: :waiting}}
      other -> other
    end

    state = flush(state)
    {:noreply, seed(%{state | viewers: Map.new(state.viewers, again)}, answer)}
  end

  def handle_info({:terminal_seed, {:error, _why}}, state), do: {:noreply, state}

  def handle_info({:terminal_size, cols, rows, owner}, state) do
    state = flush(state)
    tell_all(state, {:size, cols, rows, owner})
    {:noreply, state}
  end

  def handle_info({:terminal_exit, code}, state) do
    Terminals.closed(state.id, code)
    state |> ended(nil) |> stop(:exited)
  end

  # The program may still run, so its row stays open.
  def handle_info({:terminal_gone, _why}, state), do: stop(state, :gone)

  def handle_info(:flush, %{waiting_bytes: 0} = state), do: {:noreply, %{state | flush: nil}}
  def handle_info(:flush, state), do: {:noreply, state |> flush() |> flush_later()}

  def handle_info(:look, state) do
    again? = state.look_again?
    state = look(%{state | look: nil, look_again?: false})
    {:noreply, if(again?, do: look_soon(state), else: state)}
  end

  def handle_info({:slow, viewer, since}, state) do
    case state.viewers do
      %{^viewer => %{at: {:behind, ^since}}} ->
        tell(viewer, {:closed, :slow})
        {:noreply, leave(state, viewer)}

      _caught_up ->
        {:noreply, state}
    end
  end

  def handle_info({:DOWN, _monitor, :process, viewer, _why}, state),
    do: {:noreply, leave(state, viewer)}

  # A proposed command waits here, one that runs is followed, and an agent asks later what became of
  # its own, so this stays.
  def handle_info(
        :idle,
        %{staged: staged, run: run, proposals: proposals, viewers: viewers} = state
      )
      when map_size(viewers) == 0 and (staged != nil or run != nil or proposals != %{}),
      do: {:noreply, %{state | idle: idle()}}

  def handle_info(:idle, %{viewers: viewers} = state) when map_size(viewers) == 0,
    do: {:stop, :normal, state}

  def handle_info(:idle, state), do: {:noreply, state}

  # What they type can be a password, and agents read the log.
  @impl true
  def format_status(status), do: CrashReport.format(status, [:id])

  ## Typing

  defp owner_types(state, input) do
    state = typed(state)
    state = if enter?(input), do: own_enter(state), else: state

    case input do
      {:bytes, bytes} ->
        for piece <- InputChunker.chunk(bytes),
            do: state.backend.input(state.conn, {:bytes, piece})

      input ->
        state.backend.input(state.conn, input)
    end

    look_soon(state)
  end

  defp enter?({_kind, text}) when is_binary(text), do: String.contains?(text, ["\r", "\n"])
  defp enter?({:keys, keys}), do: :enter in keys

  defp own_enter(%{run: %{lines?: true} = run} = state),
    do: %{state | enter_at: now(), run: %{run | ours?: false}}

  defp own_enter(state), do: %{state | enter_at: now()}

  # Only where an agent types is there a keyboard to take.
  defp take_keyboard(%{owner?: true} = state), do: state

  defp take_keyboard(state) do
    if match?(%{access: :type}, state.state), do: tell_all(state, {:keyboard, :owner})
    %{state | owner?: true}
  end

  defp act_kind({:run, _command, _cwd}), do: :run
  defp act_kind(keys), do: keys

  defp same_folder({:run, _command, cwd}, %{cwd: now}) when cwd != now,
    do: {:error, "The shell moved to another folder meanwhile. Nothing ran. Try again."}

  defp same_folder(_act, _facts), do: :ok

  # The screen can have changed since the owner saw it. At a hidden prompt the command would be
  # the password, and in an editor it would land in the file.
  defp run_now(state, id, command) do
    with {:ok, facts} <- state.backend.facts(state.ref),
         {:hidden, false} <- {:hidden, Policy.hidden?(facts)},
         %{idle_shell?: true} <- facts,
         :ok <- type({:run, command, nil}, state) do
      {:ok, state |> follow(id, command, nil) |> look_soon()}
    else
      {:hidden, true} -> :no
      {:error, _why} -> :no
      _busy -> :busy
    end
  end

  # What stood at the prompt already would become part of the command: to the end of the line,
  # then everything before it goes.
  defp type({:run, command, _cwd}, %{backend: backend, conn: conn}) do
    with :ok <- backend.input(conn, {:bytes, "\x05\x15"}),
         :ok <- backend.input(conn, {:paste, command}),
         do: backend.input(conn, {:keys, [:enter]})
  end

  defp type({:send, keys}, state), do: state.backend.input(state.conn, {:keys, keys})

  defp stage_now(state, staged) do
    tell_all(state, {:staged, staged})
    Terminals.changed(state.key)
    %{state | staged: staged}
  end

  defp proposes(state, %{id: agent, session: session}, id, command) do
    proposal = %{
      id: id,
      command: command,
      state: :waits,
      code: nil,
      session: session,
      read?: false
    }

    put_in(state.proposals[agent], proposal)
  end

  defp proposal(state, id),
    do: Enum.find_value(state.proposals, fn {_agent, p} -> if p.id == id, do: p end)

  defp became(state, id, now) do
    proposals =
      Map.new(state.proposals, fn
        {agent, %{id: ^id} = proposal} -> {agent, Map.merge(proposal, now)}
        other -> other
      end)

    %{state | proposals: proposals}
  end

  defp now, do: System.monotonic_time(:millisecond)

  ## The command that runs

  # The shell was idle, so one before it has ended, whether or not it was seen.
  defp follow(state, id, command, tell) do
    state = ended(state, nil)

    run = %{
      id: id,
      tell: tell,
      proposal: nil,
      sent: now(),
      started: nil,
      code: nil,
      # bash runs the lines of a paste one by one, with marks for each. The last one counts.
      lines?: String.contains?(command, "\n"),
      ours?: state.enter_at == nil or now() - state.enter_at > @own_enter_ms,
      # Whether a mark has to come before an idle prompt means the end.
      waits?: state.marks?,
      idle?: false
    }

    %{state | run: run}
  end

  defp marked(:started, %{run: %{started: nil} = run} = state),
    do: %{state | marks?: true, run: %{run | started: now(), waits?: false}}

  defp marked(:started, %{run: %{} = run} = state), do: %{state | run: %{run | code: nil}}
  defp marked(:started, state), do: %{state | marks?: true}

  defp marked({:ended, code}, %{run: %{started: at, ours?: true} = run} = state) when at != nil do
    run = %{run | code: code}
    if run.lines?, do: %{state | run: run}, else: ended(%{state | run: run}, now())
  end

  # The command never ran, as with a mistake in its syntax, or the mark is not its own.
  defp marked({:ended, _code}, %{run: %{} = run} = state),
    do: %{state | run: %{run | waits?: false}}

  defp marked({:ended, _code}, state), do: state

  defp settled(%{run: nil} = state, _facts), do: state

  defp settled(%{run: run} = state, %{idle_shell?: true}) do
    cond do
      run.waits? and now() - run.sent < @mark_ms -> look_soon(state)
      run.idle? -> ended(state, nil)
      true -> look_soon(%{state | run: %{run | idle?: true}})
    end
  end

  defp settled(%{run: run} = state, _facts), do: %{state | run: %{run | idle?: false}}

  # Without the moment of its end, that is when the prompt came back.
  defp ended(%{run: nil} = state, _at), do: state

  defp ended(%{run: run} = state, at) do
    from = run.started || run.sent
    at = at || max(state.output_at || now(), from)
    code = if run.ours?, do: run.code
    told = %{terminal: state.id, run: run.id, code: code, ms: at - from}

    Phoenix.PubSub.broadcast(
      Ontic.PubSub,
      Terminals.topic(),
      {:terminal_ran, state.key, told}
    )

    if run.tell, do: send(run.tell, {run.tell, {:ran, code}})
    state = if run.proposal, do: tell_proposer(state, run.proposal, code), else: state
    became(%{state | run: nil}, run.id, %{state: :ended, code: code})
  end

  # The job is kept in the database, so the command stays here.
  defp tell_proposer(state, %{id: id, session: session, command: command}, code) do
    ended = %{terminal: state.id, run: id, session: session, code: code}

    with {:error, why} <- ProposalEnded.enqueue(ended),
         do: Logger.warning("end of the proposed command #{id} not told: #{inspect(why)}")

    put_in(state.ended_commands[id], command)
  end

  ## Output

  defp take(state, bytes) do
    {bytes, marks, held} = ShellMarks.take(bytes, state.held, state.id)
    state = Enum.reduce(marks, %{state | held: held, output_at: now()}, &marked/2)
    {shown, filter} = QueryFilter.filter(state.filter, bytes)
    size = state.waiting_bytes + byte_size(shown)
    state = %{state | filter: filter, waiting: [state.waiting | shown], waiting_bytes: size}

    cond do
      size == 0 -> state
      state.flush == nil -> state |> flush() |> flush_later() |> look_soon()
      size >= @flush_bytes -> state |> flush() |> look_soon()
      true -> look_soon(state)
    end
  end

  defp flush_later(state), do: %{state | flush: Process.send_after(self(), :flush, @flush_ms)}

  defp flush(%{waiting_bytes: 0} = state), do: state

  defp flush(state) do
    bytes = IO.iodata_to_binary(state.waiting)
    viewers = Map.new(state.viewers, fn {pid, joined} -> {pid, send_to(pid, joined, bytes)} end)
    %{state | viewers: viewers, waiting: [], waiting_bytes: 0}
  end

  defp send_to(pid, %{at: :live, owes: owes} = joined, bytes)
       when owes + byte_size(bytes) > @credit do
    since = make_ref()
    Process.send_after(self(), {:slow, pid, since}, @slow_ms)
    # With nothing to draw it would never ask again.
    if owes == 0, do: ack(self(), 0, pid)
    %{joined | at: {:behind, since}}
  end

  defp send_to(pid, %{at: :live} = joined, bytes) do
    tell(pid, {:output, bytes})
    %{joined | owes: joined.owes + byte_size(bytes)}
  end

  defp send_to(_pid, joined, _bytes), do: joined

  ## Seeds

  # One seed serves all who wait when it comes, also those who came after it was asked for.
  defp ask_seed(%{asked: true} = state), do: state

  defp ask_seed(state) do
    case state.backend.seed(state.conn, @seed_bytes) do
      :ok -> %{state | asked: true}
      {:error, _why} = error -> seed(state, error)
    end
  end

  defp seed(state, {:ok, %{vt: vt, size: size}}) do
    {vt, _marks, _held} = ShellMarks.take(vt, "", state.id)
    {vt, _filter} = QueryFilter.filter(QueryFilter.new(), vt)
    new = waiting(state)

    for viewer <- new do
      tell(viewer, {:seed_start, size})
      if vt != "", do: tell(viewer, {:output, vt})
      tell(viewer, :seed_end)
      if state.staged, do: tell(viewer, {:staged, state.staged})

      if state.owner? and match?(%{access: :type}, state.state),
        do: tell(viewer, {:keyboard, :owner})
    end

    # Who waited hears the state also when it is what the others know.
    known = state.state
    live = Map.new(new, &{&1, live(state.viewers[&1], byte_size(vt))})
    state = look(%{state | viewers: Map.merge(state.viewers, live)})
    if state.state == known and known, do: for(viewer <- new, do: tell(viewer, {:state, known}))
    state
  end

  defp seed(state, {:error, _why}) do
    Enum.reduce(waiting(state), state, fn viewer, state ->
      tell(viewer, {:closed, :gone})
      leave(state, viewer)
    end)
  end

  defp live(joined, size), do: %{joined | at: :live, owes: joined.owes + size}

  defp waiting(state), do: for({viewer, %{at: :waiting}} <- state.viewers, do: viewer)

  ## What stands around the screen

  # A terminal where a secret may have been typed is closed to agents for good
  # (ontic.terminals.policy), before the secret reaches the program.
  # A prompt that prints nothing makes no look, so an old one is not trusted.
  defp typed(%{state: %{hidden_input: true}} = state), do: taint(state)

  defp typed(%{looked_at: at} = state) when at != nil do
    state = if now() - at > @look_old_ms, do: look(state), else: state
    if match?(%{hidden_input: true}, state.state), do: taint(state), else: %{state | typed: true}
  end

  defp typed(state), do: %{state | typed: true}

  defp taint(state) do
    Terminals.taint(state.id)
    %{state | typed: false}
  end

  defp look_soon(%{look: nil} = state),
    do: %{state | look: Process.send_after(self(), :look, @look_ms)}

  # One is due already, perhaps too soon to see what comes of this. So another follows it.
  defp look_soon(state), do: %{state | look_again?: true}

  defp look(%{viewers: viewers, run: nil} = state) when map_size(viewers) == 0, do: state

  defp look(state) do
    with {:ok, facts} <- state.backend.facts(state.ref),
         %{access: access} <- Terminals.get(state.id) do
      now = %{
        access: access,
        foreground: if(is_binary(facts.foreground), do: facts.foreground),
        # Whether the shell stands at its prompt, and nil where the backend cannot say.
        idle: if(is_boolean(facts.idle_shell?), do: facts.idle_shell?),
        hidden_input: Policy.hidden?(facts),
        viewers: map_size(state.viewers)
      }

      # The prompt can have come just before what was typed, with no look between the two.
      state = if now.hidden_input and state.typed, do: taint(state), else: %{state | typed: false}

      if now != state.state, do: tell_all(state, {:state, now})
      settled(%{state | state: now, looked_at: now()}, facts)
    else
      # The end may be on its way with its code. Without one the row closes all the same.
      {:error, :gone} ->
        Process.send_after(self(), {:terminal_exit, nil}, @last_word_ms)
        state

      _unknown ->
        state
    end
  end

  ## Viewers

  defp leave(state, viewer) do
    state = forget(state, viewer)

    cond do
      state.viewers != %{} -> look_soon(state)
      state.idle == nil -> %{state | idle: idle()}
      true -> state
    end
  end

  defp forget(state, viewer) do
    {joined, viewers} = Map.pop(state.viewers, viewer)
    if joined, do: Process.demonitor(joined.monitor, [:flush])
    %{state | viewers: viewers}
  end

  defp idle, do: Process.send_after(self(), :idle, @idle_ms)

  defp stop(state, why) do
    state = flush(state)
    if state.staged, do: Terminals.changed(state.key)
    tell_all(state, {:closed, why})
    {:stop, :normal, state}
  end

  defp tell_all(state, event), do: for({viewer, _} <- state.viewers, do: tell(viewer, event))
  defp tell(viewer, event), do: send(viewer, {:terminal, event})
end
