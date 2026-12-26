defmodule Ontic.Updates do
  @moduledoc """
  One check and one update at a time for this machine, independent of browser tabs.

  A machine with an updater of its own (`Ontic.Updates.Machine`) needs none of
  it but the version that runs and the changelog.
  """
  use GenServer

  alias Ontic.Updates.{Host, Machine}

  @external_resource "priv/updates/CHANGELOG.md"
  @history File.read!(@external_resource)
  @poll to_timeout(second: 3)
  @active [:checking, :waiting_for_quiet, :building, :verifying, :restarting, :rolling_back]

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  defp server, do: Ontic.Env.get(:updates_server, __MODULE__)
  def topic, do: Ontic.Env.test_topic("updates")
  def snapshot, do: GenServer.call(server(), :snapshot)
  def watch, do: GenServer.call(server(), :watch)
  def current, do: snapshot().current
  def check(server \\ server()), do: GenServer.cast(server, :check)
  def apply_update(target), do: GenServer.cast(server(), {:apply, target})
  def active?(snapshot), do: snapshot.phase in @active

  @doc "Whether a newer build is there for the owner to take, as the dot at Settings shows."
  def available? do
    case Machine.status() do
      nil -> snapshot().phase == :available
      status -> match?(%{why: why} when why in [:approval, :ready, :quiet], status.waiting)
    end
  end

  def changelog(snapshot \\ snapshot()) do
    case snapshot.target do
      %{notes: [_ | _] = notes} ->
        [%{title: "In this update", groups: [%{title: nil, items: notes}]} | parse(@history)]

      _ ->
        parse(@history)
    end
  end

  def parse(markdown) do
    markdown
    |> String.split(~r/^## /m)
    |> tl()
    |> Enum.map(fn section ->
      [title | lines] = String.split(section, "\n")

      groups =
        lines
        |> Enum.join("\n")
        |> String.split(~r/^### /m)
        |> Enum.with_index()
        |> Enum.flat_map(fn {group, index} ->
          [header | items] = String.split(group, ~r/^(?:-|\*) /m)

          items =
            Enum.map(
              items,
              &(String.trim(&1) |> String.replace(~r/\s+/, " ") |> String.replace("`", ""))
            )

          if items == [],
            do: [],
            else: [%{title: if(index > 0, do: String.trim(header)), items: items}]
        end)

      %{title: String.trim(title), groups: groups}
    end)
  end

  @impl GenServer
  def init(opts) do
    provider = Keyword.get(opts, :provider, Ontic.Env.get(:updates_provider, Host))
    current = provider.current()

    snapshot = %{
      current: current,
      phase: :idle,
      target: nil,
      checked_at: nil,
      quiet: nil,
      error: nil
    }

    state = %{
      provider: provider,
      topic: Keyword.get(opts, :topic, topic()),
      snapshot: snapshot,
      task: nil,
      timer: nil,
      job: nil,
      viewers: MapSet.new(),
      interval: Keyword.get(opts, :poll, @poll)
    }

    if opts[:background] && provider.enabled?(), do: send(self(), :recover)
    {:ok, state}
  end

  @impl GenServer
  def handle_call(:snapshot, _, state), do: {:reply, state.snapshot, state}

  def handle_call(:watch, {pid, _}, state) do
    viewers = MapSet.put(state.viewers, Process.monitor(pid))
    state = %{state | viewers: viewers}

    state =
      if state.snapshot.phase == :available and state.task == nil and state.timer == nil,
        do: run(state, :quiet),
        else: state

    {:reply, state.snapshot, state}
  end

  @impl GenServer
  def handle_cast(:check, state) do
    if active?(state.snapshot) or (state.task != nil and state.task.kind != :quiet) do
      {:noreply, state}
    else
      {:noreply,
       state
       |> cancel_quiet()
       |> publish(phase: :checking, target: nil, error: nil, quiet: nil)
       |> run(:check)}
    end
  end

  def handle_cast({:apply, id}, %{snapshot: %{phase: :available, target: %{id: id}}} = state) do
    {:noreply, state |> cancel_quiet() |> publish(phase: :waiting_for_quiet) |> run(:apply)}
  end

  def handle_cast(_, state), do: {:noreply, state}

  @impl GenServer
  def handle_info(:recover, state) do
    Process.send_after(self(), :background, to_timeout(second: 15))
    {:noreply, run(state, :recover)}
  end

  def handle_info(:background, state) do
    Process.send_after(self(), :background, to_timeout(hour: 6))

    cond do
      Machine.status() != nil ->
        {:noreply, state}

      state.snapshot.phase == :updated and is_nil(state.task) ->
        {:noreply, run(state, :background)}

      state.snapshot.phase in [:idle, :available] or
          state.snapshot.error in [:source, :manifest, :timeout] ->
        handle_cast(:check, state)

      true ->
        {:noreply, state}
    end
  end

  def handle_info({:poll, token}, %{timer: token, task: nil} = state) do
    kind =
      case state.snapshot.phase do
        :available -> :quiet
        :waiting_for_quiet -> :apply
        _ -> :progress
      end

    {:noreply, run(state, kind)}
  end

  def handle_info({ref, result}, %{task: %{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, finish_task(state, result)}
  end

  def handle_info({:DOWN, ref, _, _, _}, %{task: %{ref: ref}} = state),
    do: {:noreply, finish_task(state, {:error, :unavailable})}

  def handle_info({:DOWN, ref, _, _, _}, state) do
    {:noreply, %{state | viewers: MapSet.delete(state.viewers, ref)}}
  end

  def handle_info({:timeout, ref}, %{task: %{ref: ref, pid: pid}} = state) do
    Process.exit(pid, :kill)
    {:noreply, finish_task(state, {:error, :timeout})}
  end

  def handle_info(_, state), do: {:noreply, state}

  defp cancel_quiet(%{task: %{kind: :quiet, pid: pid}} = state) do
    Process.exit(pid, :kill)
    %{state | task: nil}
  end

  defp cancel_quiet(state), do: state

  defp run(%{provider: provider, snapshot: snapshot, job: job} = state, kind) do
    task =
      Task.Supervisor.async_nolink(Ontic.Updates.Tasks, fn ->
        case kind do
          :recover ->
            provider.recover(snapshot.current)

          check when check in [:check, :background] ->
            provider.check(snapshot.current)

          :quiet ->
            provider.quiet()

          :apply ->
            case provider.quiet() do
              %{quiet: true} -> provider.start(snapshot.current, snapshot.target)
              report -> {:busy, report}
            end

          :progress ->
            provider.progress(job)
        end
      end)

    Process.send_after(self(), {:timeout, task.ref}, to_timeout(second: 45))
    %{state | task: %{kind: kind, ref: task.ref, pid: task.pid}, timer: nil}
  end

  defp finish_task(state, result), do: finish(%{state | task: nil}, state.task.kind, result)

  defp finish(state, kind, {:error, :no_bundle}) when kind in [:check, :background],
    do: finish(state, kind, nil)

  defp finish(state, :background, nil), do: publish(state, checked_at: DateTime.utc_now())

  defp finish(%{snapshot: %{phase: :updated}} = state, :background, {:error, _}), do: state

  defp finish(state, _, {:error, reason}),
    do: publish(state, phase: :failed, error: reason, target: nil)

  defp finish(state, :recover, nil), do: state
  defp finish(state, :recover, job), do: run(%{state | job: job}, :progress)

  defp finish(state, kind, target) when kind in [:check, :background] do
    state =
      publish(state,
        phase: if(target, do: :available, else: :idle),
        target: target,
        checked_at: DateTime.utc_now()
      )

    if target, do: run(state, :quiet), else: state
  end

  defp finish(state, :quiet, report) do
    state = publish(state, quiet: report)
    if MapSet.size(state.viewers) > 0, do: poll(state), else: state
  end

  defp finish(state, :apply, {:busy, report}), do: poll(publish(state, quiet: report))

  defp finish(state, :apply, {:ok, job}),
    do: poll(publish(%{state | job: job}, phase: :building, quiet: nil))

  defp finish(state, :progress, :updated), do: publish(state, phase: :updated, target: nil)
  defp finish(state, :progress, phase), do: poll(publish(state, phase: phase))

  defp poll(state) do
    token = make_ref()
    Process.send_after(self(), {:poll, token}, state.interval)
    %{state | timer: token}
  end

  defp publish(state, attrs) do
    snapshot = Map.merge(state.snapshot, Map.new(attrs))

    if snapshot != state.snapshot,
      do: Phoenix.PubSub.broadcast(Ontic.PubSub, state.topic, {:updates, snapshot})

    %{state | snapshot: snapshot}
  end
end
