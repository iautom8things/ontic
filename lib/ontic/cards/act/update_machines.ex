defmodule Ontic.Cards.Act.UpdateMachines do
  @moduledoc """
  The owner's tap on a card updates the machines it names, as Update in the sidebar does
  (`Ontic.Updates.Everywhere`). The lead of a project and the Chief of staff may offer it.

  A build with new release files needs the owner to read those, which a card does not show. So
  it is never offered here, and refused at the tap.

  Update here covers no machine that only connects to this one. A card that names one has to be
  tapped on a machine whose own Update covers all of them (`there`, `Ontic.Updates.Callers`).
  That machine updates them (`Ontic.Jobs.UpdateHere`) and says here how it went. When it is not
  heard for a minute before it began, the card is open again.
  """
  @behaviour Ontic.Cards.Act

  alias Ontic.Agents.Rest
  alias Ontic.Cards.Act
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Instances
  alias Ontic.Updates.{Callers, Everywhere, Wish}

  @files "The new build changes files that install Ontic. Read them at Update in the sidebar and tap it there."
  @path "/updates"
  # Seconds the machine that updates has to begin, and then to say how it ended. It can wait 30
  # minutes for its agents, and each update can take 45.
  @silent_s 60
  @lost_s 2 * 60 * 60
  # So long a machine that a restart made unknown counts as on its way.
  @back_s 60 * 60

  @impl Act
  def offer(args, ctx) do
    names = args["machines"] |> List.wrap() |> Enum.uniq()

    cond do
      not (Act.leads?(ctx) or Rest.chief?(ctx.agent)) ->
        {:error, "Only the lead of a project and the Chief of staff can offer an update."}

      names == [] ->
        {:error, "Name the machines to update in machines."}

      true ->
        with {:ok, seen, there} <- way(names), :ok <- ready(seen, names) do
          act = %{
            "do" => "update_machines",
            "machines" => names,
            "version" => seen.version,
            "line" => line(names, seen.version),
            "doing" => "Updating #{listed(names)}"
          }

          {:ok,
           if(there == [],
             do: act,
             else:
               Map.merge(Act.tap_at(act, where(names, there)), %{
                 "there" => there,
                 "thread" => ctx.session.thread_id
               })
           )}
        end
    end
  end

  defp line(names, version) do
    whose = if match?([_], names), do: "Its", else: "Their"

    "Ontic updates #{listed(names)} to #{version} or newer. #{whose} agents have 30 minutes to pause, " <>
      "then they are stopped and go on after it. Go back in Updates there undoes it."
  end

  defp where(names, there),
    do: "Tap this on #{listed(there, "or")}, which can update #{them(names)}."

  defp them([_one]), do: "it"
  defp them([_, _]), do: "both"
  defp them(_names), do: "all of them"

  # The machines that Update here covers, or with those that only connect here and the names of
  # the ones that cover all of `names`.
  defp way(names) do
    state = Everywhere.state()
    known = Enum.map(state.machines, & &1.name)

    case names -- known do
      [] ->
        {:ok, %{machines: state.machines, version: state.version, files?: state.changes != []},
         []}

      far ->
        peers = Callers.peers()
        callers = Callers.list(peers)

        with nil <- Enum.find_value(far, &cannot(&1, known, peers)),
             {:ok, there} <- takers(callers, names) do
          newest = [state.version | Enum.map(callers, & &1.newest)]

          seen = %{
            # What is newest for this machine alone may not be for all of them, so the builds count.
            machines: Enum.map(state.machines, &Map.delete(&1, :stage)) ++ callers,
            version: Enum.reduce(newest, &if(&2 == nil or Wish.newer?(&1, &2), do: &1, else: &2)),
            files?: state.changes != [] or Enum.any?(callers, &(&1.name in names and &1.files?))
          }

          {:ok, seen, there}
        else
          {:error, why} -> {:error, why}
          why -> {:error, why}
        end
    end
  end

  defp cannot(name, known, peers) do
    peer = is_binary(name) && (Enum.find(peers, &(&1.name == name)) || Store.get(name))

    cond do
      peer in [nil, false] and name != Instances.name() ->
        all = Enum.uniq(known ++ Enum.map(Store.list(), & &1.name))
        "#{name}: no such machine. There are #{Enum.join(all, ", ")}."

      peer && peer[:refused] ->
        peer.refused

      peer && Remote.down?(peer) ->
        "#{name} cannot be reached now. Try again once it is back."

      peer && peer[:snapshot] == %{} ->
        "#{name} needs a newer Ontic for that. Update it there first."

      peer == nil or Remote.updates(peer) == nil ->
        "#{name} has no updater that Ontic could ask."

      true ->
        nil
    end
  end

  defp takers(callers, names) do
    case {Callers.takers(callers, names), for(%{reaches: nil, name: name} <- callers, do: name)} do
      {[], []} ->
        {:error,
         "No machine updates #{listed(names)} with one tap. Offer one card for each of them."}

      {[], older} ->
        {:error,
         "#{listed(older)} #{needs(older)} a newer Ontic for that. Update #{them(older)} there first."}

      {there, _older} ->
        {:ok, there}
    end
  end

  defp needs([_one]), do: "needs"
  defp needs(_more), do: "need"

  # Another machine updates only by a tap of its own, which names itself in `runs`.
  @impl Act
  def tapped(%{"there" => [_ | _] = there}, answer) do
    if Enum.any?(there, &(answer["by"] == "peer:" <> &1)) and is_binary(answer["runs"]),
      do: :ok,
      else: {:error, "Open this card on #{listed(there, "or")} and tap it there."}
  end

  def tapped(_act, _answer), do: :ok

  @impl Act
  def check(%{"there" => [_ | _]} = act) do
    with {:ok, seen, _there} <- way(act["machines"]), do: ready(seen, act["machines"])
  end

  def check(act) do
    state = Everywhere.state()
    seen = %{machines: state.machines, version: state.version, files?: state.changes != []}
    ready(seen, act["machines"])
  end

  defp ready(seen, names) do
    mine = mine(seen, names)

    cond do
      mine == [] ->
        {:error, "Ontic does not see #{listed(names)} now. Try again later."}

      seen.files? ->
        {:error, @files}

      Enum.any?(mine, &behind?(&1, seen.version)) ->
        :ok

      true ->
        {:error, "#{listed(names)} already #{runs(names)} the newest build."}
    end
  end

  defp runs([_one]), do: "runs"
  defp runs(_names), do: "run"

  defp behind?(%{stage: stage}, _version), do: stage not in [:current, :done, :by_hand]
  defp behind?(machine, version), do: Wish.newer?(version, machine.runs)

  defp mine(seen, names), do: Enum.filter(seen.machines, &(&1.name in names))

  # However each of them came to that build. One that is out of reach can have gone back since.
  @impl Act
  def done(%{"machines" => names, "version" => version} = act) do
    callers = if act["there"], do: Callers.list(Callers.peers()), else: []

    found =
      for %{name: name, runs: runs} = machine <- Everywhere.state().machines ++ callers,
          name in names and machine[:stage] != :offline,
          into: %{},
          do: {name, runs}

    there? = Enum.all?(names, &(found[&1] == version or Wish.newer?(found[&1], version)))

    if there?, do: {:done, done_words(Map.values(found), version)}, else: :open
  end

  defp done_words([runs], _version), do: "It runs #{runs} already."

  defp done_words(runs, version) do
    case Enum.uniq(runs) do
      [same] -> "They run #{same} already."
      _several -> "They run #{version} or newer already."
    end
  end

  @impl Act
  def start(%{"there" => [_ | _]} = act), do: check(act)

  def start(act) do
    state = Everywhere.state()

    with :ok <- check(act),
         {:ok, _state} <-
           Everywhere.update_all(%{state | machines: mine(state, act["machines"])}),
         do: :ok
  end

  @impl Act
  def stand(%{"there" => [_ | _]}, answer) do
    now = DateTime.utc_now()
    "peer:" <> name = answer["by"]
    silent = Wish.age(answer["heard"], now)

    cond do
      answer["failed"] ->
        {:error, answer["failed"]}

      answer["ended"] ->
        {:done, answer["ended"], @path}

      answer["began"] == true and silent <= @lost_s ->
        :going

      answer["began"] == true ->
        {:error, "#{name} did not say how the update ended. See Updates there."}

      silent > @silent_s ->
        {:error, "#{name} went away before the update began."}

      true ->
        :going
    end
  end

  def stand(act, _answer) do
    state = Everywhere.state()
    machines = Enum.map(mine(state, act["machines"]), &{&1, stage(&1, act)})

    failed =
      for {machine, :failed} <- machines,
          do: "#{called(machine, act)}: #{machine.why || "It runs the old build."}"

    cond do
      # The updater starts after the page, so it knows no machine for a moment after a restart.
      state.machines == [] -> :going
      Enum.any?(machines, &(elem(&1, 1) == :going)) -> :going
      comes_back?(act["machines"] -- Enum.map(machines, &elem(&1, 0).name)) -> :going
      failed != [] -> {:error, "The update did not go through. #{Enum.join(failed, " ")}"}
      machines == [] -> {:error, "#{listed(act["machines"])}: not linked any more."}
      true -> {:done, Enum.map_join(machines, " ", &ended(&1, act)), @path}
    end
  end

  # After a restart the linked machines are known again one by one.
  defp comes_back?([]), do: false

  defp comes_back?(names) do
    wish = Wish.open()

    wish != nil and Enum.any?(names, &is_map_key(wish.machines, &1)) and
      DateTime.diff(DateTime.utc_now(), wish.inserted_at) < @back_s
  end

  defp stage(%{stage: stage}, _act) when stage in [:next, :updating], do: :going
  defp stage(%{stage: stage}, _act) when stage in [:failed, :asks, :by_hand], do: :failed
  defp stage(%{stage: :offline}, _act), do: :offline

  # A build that came out since is a new offer.
  defp stage(%{runs: runs}, act),
    do: if(Wish.newer?(act["version"], runs), do: :failed, else: :done)

  defp ended({machine, :offline}, act),
    do: "#{called(machine, act)} is off and updates when it is back."

  defp ended({%{runs: runs} = machine, :done}, act), do: "#{called(machine, act)} runs #{runs}."

  # The card of another machine has that machine's names.
  defp called(%{name: name}, act), do: get_in(act, ["called", name]) || name

  defp listed(names, word \\ "and")
  defp listed([name], _word), do: name

  defp listed(names, word),
    do: Enum.join(Enum.drop(names, -1), ", ") <> " #{word} " <> List.last(names)
end
