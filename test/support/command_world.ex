defmodule Ontic.CommandWorld do
  @moduledoc """
  A runner and its files in memory, for tests of a command routine's Keeper. It
  answers for `Ontic.CommandRoutines.Exec.Stub` in the calling test and keeps the
  rule of the real one: a launch makes the file of a try once, and one runner takes
  it. The clock stands still until `pass/2` moves it, and a Keeper looks when
  `look/1` says so.
  """
  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 1]

  alias Ontic.CommandRoutines.{Exec, Keeper, Run}

  @registry Ontic.CommandRoutines.Registry

  @doc "Puts the world in place for the calling test, with commands turned on."
  @spec start!() :: pid()
  def start! do
    clock = :atomics.new(1, [])
    fresh = %{clock: clock, files: %{}, alive: [], launches: [], signals: [], boot: "a"}
    world = start_supervised!({Agent, fn -> fresh end})

    Ontic.TestEnv.put(:start_background, true)

    Ontic.TestEnv.put(Exec.Stub,
      launch: fn run, env -> Agent.get_and_update(world, &launch(&1, run, env)) end,
      look: fn run -> Agent.get(world, &seen(&1, run)) end,
      drop: fn run -> Agent.get_and_update(world, &drop(&1, run)) end,
      ask_stop: fn pid -> signal(world, {:ask_stop, pid}) end,
      kill_leftovers: fn run -> signal(world, {:kill, run.group_id}) end,
      # Each runner has the group of the shell that launched it, one number before its own.
      group: fn pid -> pid - 1 end,
      boot_id: fn -> Agent.get(world, & &1.boot) end
    )

    world
  end

  @doc "Starts the Keeper of `run` on the world's clock and stops it when the test ends."
  @spec keep!(pid(), Run.t(), keyword()) :: :ok
  def keep!(world, run, opts \\ []) do
    clock = Agent.get(world, & &1.clock)
    on_exit(fn -> stop(run.id) end)
    Keeper.ensure(run, [clock: fn -> :atomics.get(clock, 1) end] ++ opts)
    settled(run.id)
  end

  @doc "Lets the Keeper of run `id` look once: `:ok`, or `:gone` when it has ended."
  @spec look(String.t()) :: :ok | :gone
  def look(id) do
    if pid = keeper(id), do: send(pid, :look)
    settled(id)
  end

  @doc "Waits until the Keeper of run `id` has done what it was sent."
  @spec settled(String.t()) :: :ok | :gone
  def settled(id) do
    if pid = keeper(id), do: :sys.get_state(pid) && :ok, else: :gone
  catch
    :exit, _ended -> :gone
  end

  @doc "The Keeper of run `id`, or nil."
  @spec keeper(String.t()) :: pid() | nil
  def keeper(id) do
    # The registry forgets one that ended a moment later.
    with [{pid, _value}] <- Registry.lookup(@registry, id), true <- Process.alive?(pid) do
      pid
    else
      _ -> nil
    end
  end

  @doc """
  Ends the Keeper of run `id` as a restart of Ontic does. It finishes the message it is on
  first: a process that dies in a query takes the test's connection along.
  """
  @spec stop(String.t()) :: :ok
  def stop(id) do
    if pid = keeper(id) do
      ref = Process.monitor(pid)
      :ok = :sys.suspend(pid)
      Process.exit(pid, :kill)
      receive(do: ({:DOWN, ^ref, :process, _pid, _reason} -> :ok))
    end

    :ok
  catch
    :exit, _ended -> :ok
  end

  @doc "Moves the clock `ms` on."
  @spec pass(pid(), pos_integer()) :: :ok
  def pass(world, ms), do: world |> Agent.get(& &1.clock) |> :atomics.add(1, ms)

  @doc "A launched runner takes the try of `run`, unless another one has it."
  @spec take(pid(), Run.t(), pos_integer()) :: :ok
  def take(world, run, pid) do
    Agent.update(world, fn state ->
      if state.files[key(run)] == :new,
        do: state |> put_file(run, {:running, pid}) |> Map.update!(:alive, &[pid | &1]),
        else: state
    end)
  end

  @doc "The runner of `run` ends and names its file, as `:exit`, `:stopped` or `:limit`."
  @spec finish(pid(), Run.t(), atom(), 0..255) :: :ok
  def finish(world, run, how, code) do
    at = DateTime.truncate(DateTime.utc_now(), :second)
    Agent.update(world, &(&1 |> put_file(run, {:ended, how, code, at}) |> Map.put(:alive, [])))
  end

  @doc "The runner vanishes without a word."
  @spec vanish(pid()) :: :ok
  def vanish(world), do: Agent.update(world, &%{&1 | alive: []})

  @doc "The machine boots again as `boot_id`."
  @spec reboot(pid(), String.t()) :: :ok
  def reboot(world, boot_id), do: Agent.update(world, &%{&1 | alive: [], boot: boot_id})

  @doc "The launches so far as `{run, environment}`, oldest first."
  @spec launches(pid()) :: [{Run.t(), [{String.t(), String.t()}]}]
  def launches(world), do: world |> Agent.get(& &1.launches) |> Enum.reverse()

  @doc "The signals so far, oldest first."
  @spec signals(pid()) :: [tuple()]
  def signals(world), do: world |> Agent.get(& &1.signals) |> Enum.reverse()

  defp launch(state, run, env) do
    files = Map.put_new(state.files, key(run), :new)
    {{:ok, 1}, %{state | files: files, launches: [{run, env} | state.launches]}}
  end

  defp seen(state, run) do
    file = Map.get(state.files, key(run), :none)

    process =
      case file do
        {:running, pid} -> if pid in state.alive, do: :alive, else: :gone
        _other -> :none
      end

    %{file: file, process: process}
  end

  defp drop(state, run) do
    if state.files[key(run)] == :new,
      do: {:dropped, put_file(state, run, :dropped)},
      else: {:taken, state}
  end

  defp signal(world, signal), do: Agent.update(world, &%{&1 | signals: [signal | &1.signals]})
  defp put_file(state, run, file), do: %{state | files: Map.put(state.files, key(run), file)}
  defp key(run), do: {run.id, run.attempt}
end
