defmodule Ontic.Updates.Everywhere do
  @moduledoc """
  One update for all of the owner's machines (ontic.web.shell.req.update_everywhere): one
  state for the page and one call for the tap.

  A page draws `state/0` and follows `topic/0`, where every change goes out as
  `{:update_everywhere, state}`. The tap hands the state it was drawn from to
  `update_all/1`, so what the owner approves is what they saw and nothing newer.

  The tap is kept in the database (`Ontic.Updates.Wish`). A linked machine gets it as one
  request and then updates itself, one on an older Ontic is asked step by step. This machine goes
  last, since its restart cuts the page, and at once when another machine asked it. A machine that is off
  takes the build when it is back.

  It also has the updater look for a new build. Of the linked machines one looks every ten
  minutes, and each one looks at once when another knows a newer build than its own updater.

  Only the owner's page and the operator key of a linked machine call `update_all/1`, `retry/1`
  and `take/3`, and their answer to a card that offers it (`Ontic.Cards.Act.UpdateMachines`). No
  tool of an agent does.
  """
  use GenServer

  require Logger

  alias Ontic.Fleet.{Peer, Remote, Store}
  alias Ontic.Instances
  alias Ontic.Updates.{Callers, FleetPicture, Machine, Nightlies, Updater, Wish}

  @idle to_timeout(minute: 1)
  @busy to_timeout(second: 5)
  # Changes of the machines come in bursts, as one snapshot after another.
  @burst 100
  # In seconds. The machines take turns, so that one of them looks for all.
  @look 9 * 60
  @turn 20
  @look_again 10 * 60
  # This machine waits no longer for the others, and says no longer how those another one asked
  # go on.
  @wait 15 * 60
  @follow 20 * 60
  # The pause before a machine that did not answer is asked again, in seconds.
  @pauses [5, 10, 20, 40, 60]
  @lost "Ontic could not keep your tap. Try again."
  @blank %{show: nil, version: nil, done: 0, total: 0, machines: [], changes: [], news: []}

  @typedoc """
  Where a machine stands, for its line and its one word:

    * `:current` runs the newest build, and nobody asked it for anything.
    * `:behind` can take a newer build.
    * `:next` was asked and has not begun. This machine waits like that for the others, since
      its restart cuts the page.
    * `:updating` checks, fetches, installs or restarts.
    * `:done` took the build of the last tap.
    * `:offline` is out of reach. After a tap it takes the build when it is back (`asked?`).
    * `:failed` tried and runs its old build, or did not begin. `why` says it. Offer Retry.
    * `:asks` has release files that were not on the page at the tap. Offer the tap again.
    * `:by_hand` runs an Ontic too old to take it from here. `why` says where to do it.
  """
  @type stage ::
          :current
          | :behind
          | :next
          | :updating
          | :done
          | :offline
          | :failed
          | :asks
          | :by_hand

  @typedoc """
  `peer` is nil for this machine. `runs` is what a person calls the build it runs. `quiet?` says
  that it waits for its agents to pause. Offer Now.
  """
  @type machine :: %{
          name: String.t(),
          peer: String.t() | nil,
          runs: String.t(),
          stage: stage(),
          asked?: boolean(),
          quiet?: boolean(),
          why: String.t() | nil
        }

  @typedoc "Release files that wait for the owner: the build that has them, the files, GitHub's comparison."
  @type change :: %{commit: String.t(), files: [String.t()], compare: String.t() | nil}

  @typedoc """
  What the page draws. `show` says which button:

    * nil: none. Every machine runs the newest build, or no machine has an updater.
    * `:offer`: "Update to VERSION".
    * `:going`: "Updating DONE of TOTAL".
    * `:stopped`: the tap is through, but a machine failed, asks or is offline.
    * `:done`: "All on VERSION", for a minute or until `dismiss/1`.

  `total` counts the machines of the tap, or before it those that would take the build.
  `news` is what `version` brings this machine, in words, the newest first and at most 20: its
  own changes and those of the builds between, as far as this machine does not run them. It is
  empty when nobody knows.
  """
  @type t :: %{
          show: :offer | :going | :stopped | :done | nil,
          version: String.t() | nil,
          done: non_neg_integer(),
          total: non_neg_integer(),
          machines: [machine()],
          changes: [change()],
          news: [String.t()]
        }

  def start_link(opts),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  defp server, do: Ontic.Env.get(:updates_everywhere, __MODULE__)

  @doc "Where `{:update_everywhere, t()}` goes out."
  @spec topic() :: String.t()
  def topic, do: Ontic.Env.test_topic("updates:everywhere")

  @doc "Subscribes the calling page and answers today's state."
  @spec watch() :: t()
  def watch do
    Phoenix.PubSub.subscribe(Ontic.PubSub, topic())
    state()
  end

  @doc "The state now. It is kept ready, so a page may ask on every mount."
  @spec state() :: t()
  def state, do: ask(:state, @blank)

  @doc """
  The owner's one tap: every machine of `seen`, the state the page drew, takes the build and
  the release files in it. A second tap, also from another page, joins the first one. Answers
  at once with the new state.
  """
  @spec update_all(t()) :: {:ok, t()} | {:error, String.t()}
  def update_all(seen), do: ask({:update_all, seen}, {:error, "Ontic is busy. Try again."})

  @doc "The owner's tap on Now: each machine on its way restarts without a wait for quiet."
  @spec now() :: {:ok, t()} | {:error, String.t()}
  def now, do: ask(:now, {:error, "Ontic is busy. Try again."})

  @doc "Tries the machine `name` once more, for the build of the last tap."
  @spec retry(String.t()) :: {:ok, t()} | {:error, String.t()}
  def retry(name), do: ask({:retry, name}, {:error, "Ontic is busy. Try again."})

  @doc """
  Takes how the update to `version` went off every page, also after a restart. An offer still
  shows, and so does all of a newer version or of another tap.
  """
  @spec dismiss(String.t()) :: :ok
  def dismiss(version), do: ask({:dismiss, version}, :ok)

  @doc """
  The tap of the owner on the linked machine `from`, for this machine alone. `seen` is
  `Ontic.Updates.Wish.read/1` of its request. This machine's own updater still finds, checks and
  compares the build. One that failed here is refused with the reason. Only a newer build or the
  owner's Retry tries again: here, or on the other machine, whose ask then has `retry`.
  """
  @spec take(String.t(), map(), Ontic.Ledger.actor()) :: :ok | {:error, term()}
  def take(from, seen, actor), do: ask({:take, from, seen, actor}, {:error, :timeout})

  @doc "What a linked machine reads of the update here, in the snapshot's `updates`."
  @spec here() :: map()
  def here, do: ask(:here, %{})

  # Every page asks, so a server that starts again must not take them along.
  defp ask(message, otherwise) do
    GenServer.call(server(), message)
  catch
    :exit, _gone -> otherwise
  end

  ## The server

  @impl GenServer
  def init(opts) do
    Ontic.Env.adopt_callers(opts[:callers])

    state = %{
      wish: nil,
      shown: @blank,
      here: %{},
      tasks: %{},
      # The machines that did not answer: how often, and when each is asked again.
      paused: %{},
      settled: nil,
      timer: nil,
      soon: nil,
      looked: nil,
      started: DateTime.utc_now(),
      told: nil,
      read: nil,
      dismissed: read_dismissed()
    }

    # As `Ontic.Updates.Machine`: a server from a checkout works only with a given updater.
    if opts[:background] || System.get_env("ONTIC_UPDATER") do
      Phoenix.PubSub.subscribe(Ontic.PubSub, Ontic.Updates.topic())
      Phoenix.PubSub.subscribe(Ontic.PubSub, Peer.topic())
      {:ok, state, {:continue, :open}}
    else
      {:ok, state}
    end
  end

  @impl GenServer
  def handle_continue(:open, state) do
    {:noreply, safely(state, fn -> go_on(%{state | wish: Wish.open()}) end)}
  end

  @impl GenServer
  def handle_call(:state, _from, state), do: {:reply, page(state), state}
  def handle_call(:here, _from, state), do: {:reply, state.here, state}

  def handle_call({:update_all, seen}, _from, state),
    do: tapped(state, fn -> tap_all(state, seen) end)

  def handle_call(:now, _from, state), do: tapped(state, fn -> hurry(state) end)
  def handle_call({:retry, name}, _from, state), do: tapped(state, fn -> tap_one(state, name) end)

  def handle_call({:dismiss, version}, _from, state) do
    before = page(state)
    state = dismissed(state, version)
    tell_pages(before, state)
    {:reply, :ok, state}
  end

  def handle_call({:take, from, seen, actor}, _from, state) do
    case safely({:error, :busy}, fn -> taken(state.wish, from, seen, actor) end) do
      {:ok, wish} -> {:reply, :ok, went_on(state, wish)}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  defp tapped(state, fun) do
    case safely({:error, @lost}, fun) do
      {:ok, wish} ->
        state = state |> dismissed(nil) |> went_on(wish)
        {:reply, {:ok, page(state)}, state}

      {:error, words} when is_binary(words) ->
        {:reply, {:error, words}, state}

      {:error, reason} ->
        Logger.error("Could not keep an update of all machines: #{inspect(reason)}")
        {:reply, {:error, @lost}, state}
    end
  end

  # A tap waits for no pause.
  defp went_on(state, wish) do
    state = %{state | wish: wish, settled: nil, paused: %{}}
    safely(state, fn -> go_on(state) end)
  end

  @impl GenServer
  def handle_info(:tick, state) do
    state = %{state | timer: nil}
    # The updater begins a moment after it was asked.
    if state.shown.show == :going, do: Machine.ask()
    # The database can have been away when this server started.
    {:noreply,
     safely(state, fn -> %{state | wish: state.wish || Wish.open()} |> look() |> go_on() end)}
  end

  def handle_info(:soon, state) do
    state = %{state | soon: nil}
    {:noreply, safely(state, fn -> go_on(state) end)}
  end

  def handle_info({:machine_update, _status}, state), do: {:noreply, soon(state)}
  def handle_info({:fleet_changed, _name, :load}, state), do: {:noreply, state}
  def handle_info({:fleet_changed, _name, _kind}, state), do: {:noreply, soon(state)}

  def handle_info({ref, answer}, %{tasks: tasks} = state) when is_map_key(tasks, ref) do
    Process.demonitor(ref, [:flush])
    {task, tasks} = Map.pop(tasks, ref)
    state = %{state | tasks: tasks}
    {:noreply, safely(state, fn -> state |> answered(task, answer) |> go_on() end)}
  end

  def handle_info({:DOWN, ref, _, _, _}, state),
    do: {:noreply, %{state | tasks: Map.delete(state.tasks, ref)}}

  def handle_info(_message, state), do: {:noreply, state}

  defp soon(%{soon: nil} = state),
    do: %{state | soon: Process.send_after(self(), :soon, @burst)}

  defp soon(state), do: state

  # The database can be away for a moment. The next tick goes on, where a crash at every tick
  # would take the whole of Ontic down.
  defp safely(otherwise, fun) do
    fun.()
  rescue
    error ->
      Logger.error(
        "An update of all machines stopped: " <> Exception.format(:error, error, __STACKTRACE__)
      )

      later_if(otherwise)
  catch
    :exit, reason ->
      Logger.error("An update of all machines stopped: #{inspect(reason)}")
      later_if(otherwise)
  end

  defp later_if(%{timer: _} = state), do: later(state)
  defp later_if(answer), do: answer

  # News of another machine comes often. It may bring the next tick forward and never puts it off.
  defp later(state) do
    pace = if state.shown.show in [:going, :done], do: @busy, else: @idle
    left = state.timer && Process.read_timer(state.timer)

    if left && left <= pace do
      state
    else
      if state.timer, do: Process.cancel_timer(state.timer)
      %{state | timer: Process.send_after(self(), :tick, pace)}
    end
  end

  ## The owner's tap

  defp tap_all(_state, %{version: nil}), do: {:error, "There is nothing to update."}

  defp tap_all(%{wish: wish}, seen) do
    changes = Enum.map(seen.changes, &%{"commit" => &1.commit, "files" => &1.files})
    names = for machine <- seen.machines, machine.stage not in [:current, :done], do: machine.name

    cond do
      wish && Wish.newer?(wish.version, seen.version) ->
        {:ok, wish}

      wish && wish.version == seen.version ->
        machines =
          Enum.reduce(names, wish.machines, fn name, machines ->
            Map.update(machines, name, fresh(name), &Map.merge(fresh(name), again(&1)))
          end)

        fields = %{changes: together(wish.changes, changes), machines: machines, asked_by: nil}
        Wish.update(:owner, wish, fields)

      names == [] ->
        {:error, "There is nothing to update."}

      true ->
        # A card can name fewer machines than wait for the tap before it.
        machines = Map.merge(unfinished(wish), Map.new(names, &{&1, fresh(&1)}))
        changes = together(if(wish, do: wish.changes, else: []), changes)
        Wish.put(:owner, wish, %{version: seen.version, changes: changes, machines: machines})
    end
  end

  # This machine begins after the others, and its wait for quiet counts from the tap.
  defp fresh(name),
    do: if(name == Instances.name(), do: Wish.tapped(DateTime.utc_now()), else: %{})

  defp hurry(%{wish: nil}), do: {:error, "Nothing waits here any more."}

  defp hurry(%{wish: wish, shown: shown}) do
    names =
      for %{stage: stage, name: name} <- shown.machines, stage in [:next, :updating], do: name

    machines =
      Map.new(wish.machines, fn {name, entry} ->
        if name in names and entry["theirs"] != true,
          # One that updates itself is asked once more, now with that word.
          do: {name, entry |> Wish.hurry() |> asked_anew(name)},
          else: {name, entry}
      end)

    Wish.update(:owner, wish, %{machines: machines})
  end

  defp asked_anew(entry, name) do
    if Enum.any?(machines(), &(&1.name == name and &1.takes == :whole)),
      do: Map.drop(entry, ["did", "at"]),
      else: entry
  end

  # One that is on its way goes on.
  defp again(%{"theirs" => true}), do: %{}
  defp again(%{"stage" => stage} = entry) when stage in ["updating", "done"], do: entry
  defp again(entry), do: Map.take(entry, ["first", "retried"])

  defp together(changes, more), do: Enum.uniq_by(more ++ changes, & &1["commit"])

  # An update that failed without a tap has no wish yet. The owner saw no release files then.
  defp tap_one(%{wish: wish, shown: shown}, name) do
    version = shown.version

    cond do
      not Enum.any?(shown.machines, &(&1.name == name)) ->
        {:error, "Ontic knows no machine by that name."}

      version == nil ->
        {:error, "There is nothing to update."}

      wish && not Wish.newer?(version, wish.version) ->
        Wish.update(:owner, wish, %{machines: Map.put(wish.machines, name, anew(wish, name))})

      true ->
        machines = wish |> unfinished() |> Map.put(name, anew(wish, name))
        changes = if wish, do: wish.changes, else: []
        Wish.put(:owner, wish, %{version: version, changes: changes, machines: machines})
    end
  end

  # Retry of a linked machine goes along with the ask, and only that has it try a failed build again.
  defp anew(wish, name) do
    if name == Instances.name(),
      do: Map.merge(fresh(name), taps(wish && wish.machines[name])),
      else: Wish.retry()
  end

  # The taps on Retry that came here stay known, so that none counts twice.
  defp taps(entry), do: Map.take(entry || %{}, ["retried"])

  defp taken(wish, from, seen, actor) do
    me = Instances.name()
    mine = (wish && wish.machines[me]) || %{}

    cond do
      Machine.status() == nil ->
        {:error, :no_updater}

      why = failed_here(Machine.status(), wish, seen) ->
        {:error, {:refused, why}}

      wish && not Wish.newer?(seen.version, wish.version) ->
        entry = mine |> again() |> asked_by_them(mine, seen)
        changes = together(wish.changes, seen.changes)
        Wish.update(actor, wish, %{changes: changes, machines: Map.put(wish.machines, me, entry)})

      true ->
        theirs =
          for machine <- machines(),
              machine.peer,
              not Wish.reached?(machine.status, seen.version),
              into: %{},
              do: {machine.name, %{"theirs" => true}}

        machines =
          theirs |> Map.merge(unfinished(wish)) |> Map.put(me, asked_by_them(%{}, mine, seen))

        changes = together(if(wish, do: wish.changes, else: []), seen.changes)
        fields = %{version: seen.version, changes: changes, machines: machines, asked_by: from}
        Wish.put(actor, wish, fields)
    end
  end

  # An ask would have the updater take the build that it skips since it failed. Each try restarts
  # this machine and copies its whole database.
  defp failed_here(status, wish, %{version: version, retry: retry}) do
    mine = (wish && wish.machines[Instances.name()]) || %{}

    cond do
      # An ask comes again when its answer was lost. Its tap counts for one try.
      retry != nil and retry in (mine["retried"] || []) ->
        if mine["stage"] in ["failed", "asks"], do: mine["why"] || "The old build runs again."

      # A try is on its way, so this ask joins it.
      retry != nil or mine["stage"] == "updating" ->
        nil

      failed = Updater.failed(status) ->
        if not Wish.newer?(version, failed.version), do: failed.why

      # The updater says for a few minutes only that it failed, and then that it skips the build.
      match?(%{last: %{ok: false}, waiting: nil}, status) and mine["stage"] == "failed" and
        mine["why"] == status.last.text and not Wish.newer?(version, wish.version) ->
        Updater.stays_failed(status.last)

      true ->
        nil
    end
  end

  defp asked_by_them(entry, before, seen) do
    entry =
      entry
      |> Map.merge(taps(before))
      |> Map.put("first", true)
      |> Wish.retried(seen.retry)

    if seen.now, do: Wish.hurry(entry), else: entry
  end

  # What the owner tapped here before and a machine that is off has yet to take.
  defp unfinished(nil), do: %{}

  defp unfinished(wish) do
    # One that was off at the tap has no stage yet.
    for {name, entry} <- wish.machines,
        entry["stage"] != "done" and entry["theirs"] != true,
        into: %{},
        do: {name, Map.merge(fresh(name), taps(entry))}
  end

  ## One step

  defp go_on(state) do
    now = DateTime.utc_now()
    machines = machines()
    state = back(state, machines)
    {wish, actions} = steps(state, machines, now)
    tasks = Enum.reduce(actions, state.tasks, &begin(&1, wish, &2))
    state = %{state | wish: wish, tasks: tasks} |> settle(machines, now) |> read_news(machines)

    shown = FleetPicture.draw(machines, state.wish, now, settled(state, now))
    shown = %{shown | news: news(machines, shown.version)}

    before = page(state)
    state = %{state | shown: shown}
    tell_pages(before, state)
    later(tell(state, machines))
  end

  # One that is out of reach is asked at once when it is back.
  defp back(state, machines) do
    away = for machine <- machines, not machine.online?, do: machine.name
    %{state | paused: Map.drop(state.paused, away)}
  end

  defp tell_pages(before, state) do
    shown = page(state)

    if shown != before,
      do: Phoenix.PubSub.broadcast(Ontic.PubSub, topic(), {:update_everywhere, shown})
  end

  # What the pages draw: what the owner dismissed comes back only for a newer version.
  defp page(%{shown: %{show: show, version: version} = shown, dismissed: gone})
       when show in [:going, :stopped, :done] and is_binary(gone) do
    if version == gone or Wish.newer?(gone, version), do: %{shown | show: nil}, else: shown
  end

  defp page(%{shown: shown}), do: shown

  defp dismissed(%{dismissed: version} = state, version), do: state

  defp dismissed(state, version) do
    if version, do: File.write(dismissed_file(), version), else: File.rm(dismissed_file())
    %{state | dismissed: version}
  end

  defp read_dismissed do
    case File.read(dismissed_file()) do
      {:ok, version} -> version
      _nothing -> nil
    end
  end

  defp dismissed_file do
    Ontic.Env.get(:update_dismissed_file) ||
      Path.join(Ontic.Paths.state_dir(), "update-dismissed")
  end

  # The other machines read it from the snapshot, which the event stream then sends again.
  defp tell(state, machines) do
    entry = (state.wish && state.wish.machines[Instances.name()]) || %{}

    here = %{
      "looked" => state.looked && DateTime.to_iso8601(state.looked),
      "version" => state.wish && state.wish.version,
      "stage" => entry["stage"] || if(state.wish && Map.delete(entry, "tap") != %{}, do: "next"),
      "why" => entry["why"],
      # Which machines Update here covers, for a card on one of them (`Ontic.Updates.Callers`).
      "reaches" =>
        for(
          %{takes: takes} = one when takes != :no <- machines,
          id = Callers.id(one.name),
          do: id
        )
    }

    if here != state.here,
      do: Phoenix.PubSub.broadcast(Ontic.PubSub, Ontic.Updates.topic(), {:update_here, here})

    %{state | here: here}
  end

  defp steps(%{wish: nil}, _machines, _now), do: {nil, []}

  defp steps(%{wish: wish} = state, machines, now) do
    busy = for {name, _action} <- Map.values(state.tasks), do: name
    # This machine comes after the others, so it sees at once that the last one is through.
    {mine, linked} = Enum.split_with(machines, &(&1.peer == nil))

    {moved, actions} =
      Enum.reduce(linked ++ mine, {wish, []}, fn machine, {wish, actions} ->
        entry = wish.machines[machine.name]

        if entry && machine.name not in busy && not paused?(state, machine) &&
             my_turn?(machine, entry, wish, machines, now) do
          {entry, action} = step(machine, entry, wish, now)
          wish = put_in(wish.machines[machine.name], entry)
          {wish, if(action, do: [{machine, action} | actions], else: actions)}
        else
          {wish, actions}
        end
      end)

    # What a machine is asked is written first, so a restart does not ask it twice.
    if moved.machines == wish.machines do
      {wish, []}
    else
      {:ok, wish} = Wish.update({:system, :updates}, wish, %{machines: moved.machines})
      {wish, actions}
    end
  end

  defp paused?(%{paused: paused, wish: wish}, machine) do
    case paused[machine.name] do
      {_times, until} -> mono() < until and not Wish.reached?(machine.status, wish.version)
      nil -> false
    end
  end

  # A machine can look online for a while after its line is gone. Without the pause it would be
  # asked again as fast as each ask fails.
  defp pause(state, name) do
    {times, _until} = state.paused[name] || {0, nil}
    seconds = Enum.at(@pauses, times) || List.last(@pauses)
    %{state | paused: Map.put(state.paused, name, {times + 1, mono() + seconds * 1_000})}
  end

  defp mono, do: System.monotonic_time(:millisecond)

  defp my_turn?(%{peer: nil}, entry, wish, machines, now) do
    entry["first"] == true or entry["since"] != nil or
      DateTime.diff(now, wish.inserted_at) > @wait or
      not Enum.any?(machines, &(&1.peer && on_its_way?(&1, wish, now)))
  end

  defp my_turn?(_linked, _entry, _wish, _machines, _now), do: true

  # One whose build GitHub still makes keeps nobody waiting, nor one that waits for its agents. One
  # that restarts does.
  defp on_its_way?(machine, wish, now) do
    entry = wish.machines[machine.name]

    entry != nil and (machine.online? or FleetPicture.restarts?(entry, now)) and
      not Wish.reached?(machine.status, wish.version) and
      entry["stage"] in [nil, "next", "updating"] and entry["why"] == nil and
      not FleetPicture.quiet?(machine.status, entry)
  end

  defp step(machine, entry, wish, now) do
    cond do
      Wish.reached?(machine.status, wish.version) ->
        {Wish.stage(entry, "done"), nil}

      entry["theirs"] || not machine.online? ->
        {entry, nil}

      entry["stage"] in ["failed", "asks", "by_hand"] and machine.takes != :whole ->
        {entry, nil}

      machine.takes == :no ->
        {Wish.stage(entry, "by_hand", FleetPicture.by_hand(machine.name)), nil}

      machine.takes == :whole ->
        whole(machine.here, entry, wish, now)

      true ->
        machines = if machine.peer == nil, do: Updater.machines()
        Wish.step(entry, machine.status, wish, now, machines)
    end
  end

  # A machine that updates itself is asked once and says how it goes.
  defp whole(_here, entry, _wish, now) when not is_map_key(entry, "did"),
    do: {Wish.sent(entry, now), :update}

  defp whole(%{"version" => version, "stage" => stage, "why" => why}, entry, wish, now)
       when is_binary(version) and stage in ["next", "updating", "failed", "asks"] do
    cond do
      Wish.newer?(wish.version, version) -> unheard(entry, now)
      is_binary(why) -> {Wish.stage(entry, stage, String.slice(why, 0, 500)), nil}
      true -> {Wish.stage(entry, stage), nil}
    end
  end

  defp whole(_nothing, entry, _wish, now), do: unheard(entry, now)

  defp unheard(%{"stage" => stage} = entry, now) when stage in ["next", "updating"] do
    if Wish.age(entry["at"], now) > Wish.begins(),
      do: {Wish.stage(entry, "failed", "It did not begin."), nil},
      else: {entry, nil}
  end

  defp unheard(entry, _now), do: {entry, nil}

  defp begin({machine, action}, wish, tasks) do
    task =
      Task.Supervisor.async_nolink(Ontic.Updates.Tasks, fn -> run(machine.peer, action, wish) end)

    Map.put(tasks, task.ref, {machine.name, action})
  end

  defp run(nil, action, _wish), do: Machine.run(action)

  defp run(peer, :update, wish),
    do: Remote.operate_update(peer, {:update, wish.version, wish.changes, wish.machines[peer]})

  defp run(peer, action, _wish), do: Remote.operate_update(peer, action)

  # An action that was taken shows in what the updater says next.
  defp answered(state, {name, _action}, {:ok, _status}),
    do: %{state | paused: Map.delete(state.paused, name)}

  defp answered(state, {_name, action}, _error) when action in [:check, :restart, :news],
    do: state

  defp answered(%{wish: %{machines: machines} = wish} = state, {name, action}, {:error, reason})
       when is_map_key(machines, name) do
    entry = refused(machines[name], name, action, reason)

    {:ok, wish} =
      Wish.update({:system, :updates}, wish, %{machines: Map.put(machines, name, entry)})

    state = %{state | wish: wish}
    if reason == :offline, do: pause(state, name), else: state
  end

  defp answered(state, _task, _error), do: state

  # Out of reach, it is asked again after a pause, or once it is back.
  defp refused(entry, _name, _action, :offline), do: Map.drop(entry, ["did", "at"])
  defp refused(entry, _name, _action, :timeout), do: entry

  defp refused(entry, name, _action, :not_from_here),
    do: Wish.stage(entry, "by_hand", FleetPicture.by_hand(name))

  defp refused(entry, name, action, {:refused, text}), do: refused(entry, name, action, text)

  defp refused(entry, _name, action, text) when is_binary(text) do
    text = String.slice(text, 0, 500)

    cond do
      text =~ "Approve updates on" -> Wish.stage(entry, "by_hand", text)
      action == :update -> Wish.stage(entry, "failed", text)
      true -> Wish.said(entry, text)
    end
  end

  defp refused(entry, _name, _action, _reason),
    do: Wish.stage(entry, "failed", "It did not begin.")

  # A wish ends a minute after the last machine took it. One of another machine ends here once
  # that one no longer has a machine on its way.
  defp settle(%{wish: nil} = state, _machines, _now), do: %{state | settled: nil}

  defp settle(%{wish: wish} = state, machines, now) do
    lines = FleetPicture.draw(machines, wish, now, 0).machines
    moving? = Enum.any?(lines, &(wish.machines[&1.name] && FleetPicture.moves?(&1)))

    known? =
      Enum.all?(Map.keys(wish.machines), fn name -> Enum.any?(lines, &(&1.name == name)) end)

    done? = known? and Enum.all?(Map.values(reached(wish, machines)))
    followed? = wish.asked_by && DateTime.diff(now, wish.inserted_at) > @follow
    mine? = reached(wish, machines)[Instances.name()] == true
    state = %{state | settled: if(moving?, do: nil, else: state.settled || now)}

    if (done? and settled(state, now) >= 60) or (followed? && mine?) do
      {:ok, _wish} = Wish.finish(wish)
      %{state | wish: nil, settled: nil}
    else
      state
    end
  end

  defp reached(wish, machines) do
    for machine <- machines,
        wish.machines[machine.name],
        into: %{},
        do: {machine.name, Wish.reached?(machine.status, wish.version)}
  end

  defp settled(%{settled: nil}, _now), do: 0
  defp settled(%{settled: since}, now), do: DateTime.diff(now, since)

  ## The machines

  # A machine without an updater, a checkout for one, is no part of it.
  defp machines do
    status = Machine.status()
    me = Instances.name()

    mine =
      if status,
        do: [%{name: me, peer: nil, status: status, online?: true, takes: :steps, here: nil}],
        else: []

    linked =
      for peer <- Store.list(),
          peer.name != me and Store.opens?(peer),
          status = Remote.updates(peer) do
        %{
          name: peer.name,
          peer: peer.name,
          status: status,
          online?: not Remote.down?(peer),
          takes: takes(peer),
          here: Remote.update_there(peer)
        }
      end

    mine ++ linked
  end

  defp takes(peer) do
    cond do
      Remote.update_there(peer) -> :whole
      Remote.updates_from_here?(peer) -> :steps
      true -> :no
    end
  end

  ## A new build

  defp look(state) do
    now = DateTime.utc_now()
    machines = machines()

    with false <- Ontic.Application.quiet?(),
         %{status: %{work: nil} = status} <- Enum.find(machines, &(&1.peer == nil)),
         true <- not match?(%{why: :quiet}, status.waiting),
         false <- moving?(state),
         true <- look?(state, machines, status, now) do
      task = Task.Supervisor.async_nolink(Ontic.Updates.Tasks, fn -> Machine.run(:check) end)
      tasks = Map.put(state.tasks, task.ref, {Instances.name(), :check})
      %{state | looked: now, tasks: tasks, told: FleetPicture.newest(machines)}
    else
      _not_now -> state
    end
  end

  # A machine that waits for its own build does not keep the others from a newer one. This one
  # is asked already while it waits like that.
  defp moving?(%{shown: %{show: :going} = shown, wish: wish}) do
    Enum.any?(shown.machines, &FleetPicture.moves?/1) or
      (wish != nil and wish.machines[Instances.name()]["held"] != nil)
  end

  defp moving?(_state), do: false

  defp look?(state, machines, status, now) do
    newest = FleetPicture.newest(machines)
    mine = DateTime.diff(now, state.looked || state.started)

    if Wish.newer?(newest, FleetPicture.knows(status)) do
      newest != state.told or mine >= @look_again
    else
      others =
        for %{online?: true, here: %{"looked" => "" <> at}} = one <- machines, do: {one.name, at}

      turn = Enum.count(others, fn {name, _at} -> name < Instances.name() end)
      ages = for {_name, at} <- others, do: Wish.age(at, now)
      Enum.min([mine | ages]) >= @look + turn * @turn
    end
  end

  ## What is new

  # The page heads it with `version`, so it holds what that build brings this machine. A machine
  # further behind has its build on its own line and adds nothing the owner has read before.
  defp news(machines, version) do
    mine = Enum.find_value(machines, &(&1.peer == nil && &1.status.runs.version)) || version
    builds = if Wish.newer?(version, oldest(machines)), do: Nightlies.known(), else: []

    for(
      build <- builds,
      build.version == version or
        (Wish.newer?(build.version, mine) and Wish.newer?(version, build.version)),
      change <- build.changes,
      do: change.text
    )
    |> Enum.take(20)
  end

  defp oldest(machines) do
    machines
    |> Enum.map(& &1.status.runs.version)
    |> Enum.filter(&(is_binary(&1) and match?({:ok, _}, Version.parse(&1))))
    |> Enum.min(Version, fn -> nil end)
  end

  # GitHub allows few requests without a login, so it is asked once for each build.
  defp read_news(state, machines) do
    newest = FleetPicture.newest(machines)

    if newest not in [nil, state.read] and Wish.newer?(newest, oldest(machines)) do
      task =
        Task.Supervisor.async_nolink(Ontic.Updates.Tasks, fn -> Nightlies.know([newest]) end)

      %{state | read: newest, tasks: Map.put(state.tasks, task.ref, {nil, :news})}
    else
      state
    end
  end
end
