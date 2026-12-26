defmodule Ontic.CommandRoutines.Keeper do
  @moduledoc """
  Follows one open run (ontic.command_routines). It looks once a second, asks
  `Ontic.CommandRoutines.Next` what to do and does it. It holds nothing the row and
  the files don't: when it crashes, the sweep starts another one and the command
  never notices.

  A look that fails, such as one while the database is away, is made again a second
  later. After ten in a row the Keeper leaves the run to the sweep. What a broken
  part would have added is left out, so no log, result or signal that fails can
  keep a run open.

  Logs name an error and never quote it, since its message can hold the script.
  """
  use GenServer, restart: :temporary

  require Logger

  alias Ontic.{CommandRoutines, Repo, Secrets}
  alias Ontic.CommandRoutines.{Environment, Exec, Limits, Log, Next, Run, Runs}
  alias Ontic.Ops.Quiet

  @registry Ontic.CommandRoutines.Registry
  @supervisor Ontic.CommandRoutines.Keepers

  @reread_ms 30_000
  @signal_ms 5_000
  @log_ms 2_000
  @most_failures 10

  # What a Keeper knows of the current try alone.
  @new_try %{
    launches: 0,
    launched_ms: nil,
    launch_error: nil,
    missing: 0,
    missed_ms: nil,
    asked_ms: nil,
    signalled_ms: nil
  }

  @doc """
  Makes sure `run` has a Keeper, unless this Ontic follows no commands
  (`Ontic.CommandRoutines.background?/0`). Options: `:boot?` when Ontic has just
  started, so a live runner counts as a restart the run lived through, and `:clock`,
  a function that gives milliseconds, for tests.
  """
  @spec ensure(Run.t(), keyword()) :: :ok
  def ensure(%Run{id: id}, opts \\ []) do
    if CommandRoutines.background?() do
      args = %{
        id: id,
        boot?: Keyword.get(opts, :boot?, false),
        clock: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end),
        callers: Ontic.Env.test_callers()
      }

      case DynamicSupervisor.start_child(@supervisor, {__MODULE__, args}) do
        {:ok, _pid} -> :ok
        {:error, {:already_started, _pid}} -> :ok
        {:error, _reason} -> Logger.error("command run #{id} got no keeper")
      end
    end

    :ok
  end

  @doc "Tells the Keeper of run `id` to read its row again, after a stop, a pause or a delete."
  @spec poke(String.t()) :: :ok
  def poke(run_id), do: GenServer.cast(via(run_id), :poke)

  @doc false
  def start_link(%{id: id} = args), do: GenServer.start_link(__MODULE__, args, name: via(id))

  defp via(id), do: {:via, Registry, {@registry, id}}

  @impl GenServer
  def init(%{callers: callers} = args) do
    Ontic.Env.adopt_callers(callers)

    state =
      args
      |> Map.take([:id, :boot?, :clock])
      |> Map.merge(@new_try)
      |> Map.merge(%{
        run: nil,
        read_ms: nil,
        boot_id: nil,
        timer: nil,
        failures: 0,
        log_bytes: 0,
        logged_ms: nil
      })

    {:ok, state, {:continue, :look}}
  end

  @impl GenServer
  def handle_continue(:look, state) do
    # The machine can't boot again while this process lives, so once is enough.
    look(%{state | boot_id: safely(fn -> Exec.impl().boot_id() end, nil)})
  end

  @impl GenServer
  def handle_info(:look, state), do: look(state)
  def handle_info(_other, state), do: {:noreply, state}

  @impl GenServer
  def handle_cast(:poke, state), do: look(%{state | read_ms: nil})

  # A crash report must not hold the script or its environment.
  @impl GenServer
  def format_status(status), do: Map.replace_lazy(status, :state, &Map.delete(&1, :run))

  defp look(state) do
    if state.timer, do: Process.cancel_timer(state.timer)

    case step(state) do
      {:done, state} ->
        {:stop, :normal, state}

      {:go_on, state} ->
        {:noreply, %{state | timer: Process.send_after(self(), :look, Limits.look_ms())}}
    end
  end

  defp step(state) do
    case read(state) do
      %{run: %Run{finished_at: nil}} = state ->
        {look, state} = observe(state)
        state = state |> count_restart(look) |> learn_group(look)
        {next, state} = act(Next.next(state.run, look), look, state)
        {next, %{state | failures: 0}}

      state ->
        {:done, state}
    end
  catch
    kind, reason ->
      Logger.error("command run #{state.id}: a look failed, #{name(kind, reason)}")
      failures = state.failures + 1
      {if(failures < @most_failures, do: :go_on, else: :done), %{state | failures: failures}}
  end

  defp read(state) do
    now = state.clock.()

    if state.read_ms == nil or now - state.read_ms >= @reread_ms,
      do: take(%{state | read_ms: now}, Repo.get(Run, state.id)),
      else: state
  end

  # A new try starts with nothing launched and nothing missed.
  defp take(%{run: %Run{attempt: attempt}} = state, %Run{attempt: other} = run)
       when attempt != other,
       do: state |> Map.merge(@new_try) |> Map.put(:run, run)

  defp take(state, run), do: %{state | run: run}

  defp observe(state) do
    seen = Exec.impl().look(state.run)
    now = state.clock.()
    state = count_missing(state, seen, now)

    look = %{
      file: seen.file,
      process: seen.process,
      now: DateTime.utc_now(),
      draining?: seen.file in [:none, :new] and Quiet.draining?(),
      boot_id: state.boot_id,
      launches: state.launches,
      since_launch_ms: since(state.launched_ms, now),
      launch_error: state.launch_error,
      missing: state.missing,
      since_stop_ms: since(state.asked_ms, now)
    }

    {look, state}
  end

  defp since(nil, _now), do: nil
  defp since(at, now), do: now - at

  defp past?(at, now, wait), do: at == nil or now - at >= wait

  defp count_missing(state, %{process: :alive}, _now), do: %{state | missing: 0, missed_ms: nil}
  defp count_missing(state, %{process: :unknown}, _now), do: state

  defp count_missing(state, seen, now) do
    followed? = match?({:running, _pid}, seen.file) or state.run.pid != nil

    if followed? and state.missing < Limits.missing_looks() and
         past?(state.missed_ms, now, Limits.missing_wait_ms()),
       do: %{state | missing: state.missing + 1, missed_ms: now},
       else: state
  end

  defp count_restart(%{boot?: true} = state, %{process: :alive}) do
    Runs.survived(state.run)
    %{state | boot?: false}
  end

  defp count_restart(state, _look), do: state

  # ps can fail to answer when the pid is saved. Without the group nothing could end a
  # runner that ignores a stop, or what a runner that vanished left behind.
  defp learn_group(%{run: %Run{pid: pid, group_id: nil}} = state, %{process: :alive} = look)
       when pid != nil do
    with {:running, ^pid} <- look.file,
         group when group != nil <- group(pid),
         {:ok, run} <- Runs.follow(state.run, pid, group) do
      %{state | run: run}
    else
      _no_answer -> state
    end
  end

  defp learn_group(state, _look), do: state

  ## Acting

  defp act(:wait, look, state), do: {:go_on, tell_log(state, look)}

  defp act(:launch, _look, state) do
    case Runs.claim(state.run, state.boot_id) do
      {:ok, run} -> {:go_on, launch(%{state | run: run, boot?: false})}
      :taken -> read_again(state)
    end
  end

  # The group of the runner that has it, since a launch that lost had another one.
  defp act({:follow, pid}, _look, state) do
    case Runs.follow(state.run, pid, group(pid)) do
      {:ok, run} -> {:go_on, %{state | run: run}}
      :taken -> read_again(state)
    end
  end

  defp act(:ask_stop, look, state) do
    now = state.clock.()

    if past?(state.signalled_ms, now, @signal_ms) do
      safely(fn -> Exec.impl().ask_stop(runner(look, state)) end, :ok)
      {:go_on, %{state | asked_ms: state.asked_ms || now, signalled_ms: now}}
    else
      {:go_on, state}
    end
  end

  defp act(:kill, _look, state) do
    kill_leftovers(state)
    {:go_on, state}
  end

  # The next look finds the file dropped, or a slow runner that has it after all.
  defp act(:give_up, _look, state) do
    Exec.impl().drop(state.run)
    {:go_on, state}
  end

  defp act({:end, ending}, look, state) do
    if lost_here?(look, state), do: kill_leftovers(state)

    case Runs.settle(state.run, ending, said(state.run)) do
      {:ended, run} -> {:done, %{state | run: run}}
      {:retry, run} -> {:go_on, take(state, run)}
      :taken -> read_again(state)
    end
  end

  defp read_again(state), do: {:go_on, %{state | read_ms: nil}}

  defp runner(%{file: {:running, pid}}, _state), do: pid
  defp runner(_look, state), do: state.run.pid

  # After a restart of the machine the group's number belongs to somebody else.
  defp lost_here?(%{missing: missing} = look, state),
    do:
      missing > 0 and not match?({:ended, _, _, _}, look.file) and
        state.run.boot_id == state.boot_id

  defp group(pid), do: safely(fn -> Exec.impl().group(pid) end, nil)

  defp kill_leftovers(%{run: run}),
    do: safely(fn -> Exec.impl().kill_leftovers(run) end, :ok)

  defp launch(%{run: run} = state) do
    launched =
      safely(
        fn ->
          routine = run.routine_id && CommandRoutines.get(run.routine_id)
          dir = Exec.dir(run.id, run.attempt)
          Exec.impl().launch(run, Environment.build(run, dir, routine && routine.last_success_at))
        end,
        {:error, nil}
      )

    state = %{state | launches: state.launches + 1, launched_ms: state.clock.()}

    case launched do
      {:ok, _group_id} -> %{state | launch_error: nil}
      {:error, reason} -> %{state | launch_error: reason}
    end
  end

  ## The log and what it said

  # Pages read the file themselves. This only says that it grew.
  defp tell_log(state, %{process: :alive}) do
    now = state.clock.()

    if past?(state.logged_ms, now, @log_ms),
      do: safely(fn -> tell_growth(state) end, state) |> Map.put(:logged_ms, now),
      else: state
  end

  defp tell_log(state, _look), do: state

  defp tell_growth(%{run: run} = state) do
    %{bytes: bytes} = Log.tail(run, 1)

    if bytes != state.log_bytes do
      message = {:command_log, run.id, Log.last_line(run)}
      Phoenix.PubSub.broadcast(Ontic.PubSub, CommandRoutines.topic(), message)
    end

    %{state | log_bytes: bytes}
  end

  defp said(run) do
    path = Path.join(Exec.dir(run.id, run.attempt), "result.md")

    screened(
      safely(fn -> Log.result(run) end, "Ontic could not read what it said. It is in #{path}."),
      safely(fn -> Log.last_line(run) end, nil),
      path
    )
  end

  @doc """
  What a run said, fit to keep and to hand to an agent: each secret redacted. With
  no verdict after two tries, the result gives way to a sentence with the `path` of
  its file, and the last line is left out.
  """
  @spec screened(String.t(), String.t() | nil, Path.t()) :: Runs.said()
  def screened(result, last_line, path) do
    unchecked = "Ontic could not check this text for secrets. It is in #{path}."
    %{result: screen(result, unchecked), last_line: screen(last_line, nil)}
  end

  defp screen(text, _unchecked) when text in [nil, ""], do: nil

  defp screen(text, unchecked) do
    case verdict(text) do
      :clean -> text
      {:found, findings} -> Secrets.redact(text, findings)
      {:error, _reason} -> unchecked
    end
  end

  defp verdict(text) do
    with {:error, _reason} <- scan(text), do: scan(text)
  end

  defp scan(text), do: safely(fn -> Secrets.screen(text) end, {:error, "The scan raised."})

  defp safely(fun, default) do
    fun.()
  catch
    kind, reason ->
      Logger.warning("a command run goes on without a part that failed, #{name(kind, reason)}")
      default
  end

  defp name(:error, reason), do: inspect(Exception.normalize(:error, reason).__struct__)
  defp name(kind, _reason), do: to_string(kind)
end
