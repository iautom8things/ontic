defmodule Ontic.Updates.Machine do
  @moduledoc """
  What this machine's updater last said (`Ontic.Updates.Updater`), for the
  Machines page, Settings and Home (ontic.web.shell.req.machine_updates).

  It asks once a minute, and every few seconds while a page watches it or an
  update is under way. A change goes out on `Ontic.Updates.topic/0` as
  `{:machine_update, status}`. `status/0` is nil on a machine without an
  updater, where `Ontic.Updates` does the work.

  It also keeps the owner's last approval (`asked`), in a file so that it outlives
  the restart it leads to. So a page can say what became of a tap until the new
  build has run for a few minutes.

  When the build that runs or waits is another one, it has `Ontic.Updates.Nightlies`
  read what changed, so the changelog is there before a page asks for it.

  `run/1` is for the owner's own taps, and for the look of `Ontic.Updates.Everywhere` for a new
  build. No tool and no agent route calls it.
  """
  use GenServer

  alias Ontic.Attention
  alias Ontic.Ops.Quiet
  alias Ontic.Updates.{Nightlies, Updater}

  @idle to_timeout(minute: 1)
  @watched to_timeout(second: 10)
  @busy to_timeout(second: 3)
  # With automatic updates off nothing else looks for a new build.
  @look to_timeout(hour: 6)

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  defp server, do: Ontic.Env.get(:updates_machine, __MODULE__)

  @doc "What the updater last said, or nil without one."
  @spec status() :: Updater.status() | nil
  def status, do: GenServer.call(server(), :status)

  @doc "As `status/0`, and asks more often until the calling page is gone."
  @spec watch() :: Updater.status() | nil
  def watch, do: GenServer.call(server(), :watch)

  @doc "Has it ask the updater now, and not at the next turn."
  @spec ask() :: :ok
  def ask, do: GenServer.cast(server(), :ask)

  @doc """
  Asks the updater for `action` and answers once it took it.

  An approval names the build the owner read. The updater compares its release
  files with those of the build that waits now: a newer build with the same files
  goes in, and one that changed them again asks again. An approval of something
  that no longer asks changes nothing. An error is the updater's refusal of the action itself,
  never a status that could not be read after it.
  """
  @spec run(Updater.action()) :: {:ok, Updater.status()} | {:error, term()}
  def run(action) do
    # Named first, so an answer that comes late never reaches another server.
    server = server()

    with {:ok, before} <- read(server) do
      if match?({:approve, _}, action) and not asks?(before) do
        put_status(server, before, nil)
      else
        case Updater.run(action) do
          :ok ->
            with {:ok, status} <- read(server),
                 do: put_status(server, status, {action, before})

          error ->
            with {:ok, _status} <- put_status(server, before, nil), do: error
        end
      end
    end
  end

  # The status can fail for a moment, as when a build is removed while the updater reads it.
  # That is no answer to an action, so it is asked again, and then the last good one counts.
  defp read(server, tries \\ 3) do
    case {Updater.status(), tries} do
      {{:ok, status}, _tries} ->
        {:ok, status}

      {{:error, :no_updater} = error, _tries} ->
        error

      {error, 1} ->
        if status = GenServer.call(server, :status), do: {:ok, status}, else: error

      {_error, tries} ->
        Process.sleep(300)
        read(server, tries - 1)
    end
  end

  defp asks?(status), do: match?(%{why: :approval}, status.waiting)

  defp put_status(server, status, taken),
    do: {:ok, GenServer.call(server, {:put, count_agents(status), taken})}

  defp count_agents(%{work: work, waiting: waiting} = status) do
    if work == :waiting or match?(%{why: :quiet}, waiting),
      do: %{status | agents: Quiet.report().agents},
      else: status
  end

  @impl GenServer
  def init(opts) do
    Ontic.Env.adopt_callers(opts[:callers])
    # A server from a checkout does no background work, but asks an updater it was given.
    if opts[:background] || System.get_env("ONTIC_UPDATER"), do: send(self(), :ask)

    {:ok,
     %{
       status: nil,
       topic: Ontic.Updates.topic(),
       viewers: MapSet.new(),
       task: nil,
       timer: nil,
       looked: now(),
       asked: read_asked()
     }}
  end

  @impl GenServer
  def handle_call(:status, _from, state), do: {:reply, state.status, state}

  def handle_call({:put, status, taken}, _from, state) do
    # An answer still on its way is older than this one.
    state = %{state | asked: take(state.asked, taken), task: nil} |> put(status) |> later()
    {:reply, state.status, state}
  end

  def handle_call(:watch, {pid, _tag}, state) do
    if state.status && MapSet.size(state.viewers) == 0, do: send(self(), :ask)
    {:reply, state.status, update_in(state.viewers, &MapSet.put(&1, Process.monitor(pid)))}
  end

  @impl GenServer
  def handle_cast(:ask, state), do: handle_info(:ask, state)

  @impl GenServer
  def handle_info(:ask, %{task: nil} = state) do
    look? = match?(%{automatic: :off, work: nil}, state.status) and now() - state.looked >= @look

    task =
      Task.Supervisor.async_nolink(Ontic.Updates.Tasks, fn ->
        if look?, do: Updater.run(:check)
        with {:ok, status} <- Updater.status(), do: {:ok, count_agents(status)}
      end)

    {:noreply, %{state | task: task.ref, looked: if(look?, do: now(), else: state.looked)}}
  end

  def handle_info({ref, answer}, %{task: ref} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, answered(state, answer)}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{task: ref} = state),
    do: {:noreply, answered(state, {:error, :stopped})}

  def handle_info({:DOWN, ref, _, _, _}, state),
    do: {:noreply, update_in(state.viewers, &MapSet.delete(&1, ref))}

  def handle_info(_message, state), do: {:noreply, state}

  # One bad answer keeps the last good one.
  defp answered(state, answer) do
    state = %{state | task: nil}

    case answer do
      {:ok, status} -> state |> put(status) |> later()
      _error -> later(state)
    end
  end

  defp later(%{timer: timer} = state) do
    if timer, do: Process.cancel_timer(timer)
    %{state | timer: Process.send_after(self(), :ask, pace(state))}
  end

  defp pace(%{status: nil}), do: @idle
  defp pace(%{status: %{work: work}}) when work != nil, do: @busy
  defp pace(%{asked: asked}) when asked != nil, do: @watched
  defp pace(%{viewers: viewers}), do: if(MapSet.size(viewers) > 0, do: @watched, else: @idle)

  defp put(state, status) do
    asked = Updater.follow(state.asked, status, DateTime.utc_now())
    if asked != (state.status && state.status.asked), do: write_asked(asked)
    state = %{state | asked: asked}
    status = %{status | asked: asked}

    if status == state.status do
      state
    else
      Phoenix.PubSub.broadcast(Ontic.PubSub, state.topic, {:machine_update, status})
      if on_home(status) != on_home(state.status), do: Attention.broadcast()

      if versions(status) != versions(state.status),
        do: Task.Supervisor.start_child(Ontic.Updates.Tasks, fn -> Nightlies.refresh(status) end)

      %{state | status: status}
    end
  end

  defp versions(nil), do: nil
  defp versions(status), do: {status.runs.version, status.waiting && status.waiting.version}

  defp on_home(nil), do: nil

  defp on_home(status) do
    {status.waiting, status.asked, Updater.stage(status), status.agents,
     match?(%{ok: false}, status.last) && status.last.at}
  end

  ## The owner's last approval

  defp take(_asked, {{:approve, commit}, before}), do: Updater.approval(commit, before)

  defp take(%{} = asked, {:restart, _before}), do: %{asked | hurry: true}
  defp take(_asked, {:back, _before}), do: nil
  defp take(asked, _other), do: asked

  defp asked_file,
    do:
      Ontic.Env.get(:updates_asked_file) ||
        Path.join(Ontic.Paths.state_dir(), "update-asked.json")

  defp read_asked do
    with {:ok, text} <- File.read(asked_file()),
         {:ok, json} <- Jason.decode(text) do
      Updater.asked(json)
    else
      _nothing -> nil
    end
  end

  defp write_asked(nil), do: File.rm(asked_file())
  defp write_asked(asked), do: File.write(asked_file(), Jason.encode!(asked))

  defp now, do: System.monotonic_time(:millisecond)
end
