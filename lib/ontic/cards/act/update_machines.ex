defmodule Ontic.Cards.Act.UpdateMachines do
  @moduledoc """
  The owner's tap on a card updates the machines it names, as Update in the sidebar does
  (`Ontic.Updates.Everywhere`). The lead of a project and the Chief of staff may offer it.

  A build with new release files needs the owner to read those, which a card does not show. So
  it is never offered here, and refused at the tap.
  """
  @behaviour Ontic.Cards.Act

  alias Ontic.Agents.Rest
  alias Ontic.Cards.Act
  alias Ontic.Updates.{Everywhere, Wish}

  @files "The new build changes files that install Ontic. Read them at Update in the sidebar and tap it there."
  @path "/updates"

  @impl Act
  def offer(args, ctx) do
    state = Everywhere.state()
    names = args["machines"] |> List.wrap() |> Enum.uniq()
    known = Enum.map(state.machines, & &1.name)
    unknown = Enum.reject(names, &(&1 in known))

    cond do
      not (Act.leads?(ctx) or Rest.chief?(ctx.agent)) ->
        {:error, "Only the lead of a project and the Chief of staff can offer an update."}

      names == [] ->
        {:error, "Name the machines to update in machines."}

      unknown != [] ->
        {:error,
         "#{Enum.map_join(unknown, ", ", &to_string/1)}: no such machine. There are #{Enum.join(known, ", ")}."}

      true ->
        act = %{
          "do" => "update_machines",
          "machines" => names,
          "version" => state.version,
          "line" => line(names, state.version),
          "doing" => "Updating #{listed(names)}"
        }

        with :ok <- check(act), do: {:ok, act}
    end
  end

  defp line(names, version) do
    whose = if match?([_], names), do: "Its", else: "Their"

    "Ontic updates #{listed(names)} to #{version} or newer. #{whose} agents have 30 minutes to pause, " <>
      "then they are stopped and go on after it. Go back in Updates there undoes it."
  end

  @impl Act
  def check(act) do
    state = Everywhere.state()

    cond do
      mine(state, act) == [] ->
        {:error, "Ontic does not see #{listed(act["machines"])} now. Try again later."}

      state.changes != [] ->
        {:error, @files}

      behind(state, act) != [] ->
        :ok

      true ->
        {:error, "#{listed(act["machines"])} already #{runs(act)} the newest build."}
    end
  end

  defp runs(%{"machines" => [_one]}), do: "runs"
  defp runs(_act), do: "run"

  defp behind(state, act),
    do: Enum.reject(mine(state, act), &(&1.stage in [:current, :done, :by_hand]))

  defp mine(state, act), do: Enum.filter(state.machines, &(&1.name in act["machines"]))

  @impl Act
  def start(act) do
    state = Everywhere.state()

    with :ok <- check(act),
         {:ok, _state} <- Everywhere.update_all(%{state | machines: mine(state, act)}),
         do: :ok
  end

  @impl Act
  def stand(act) do
    state = Everywhere.state()
    machines = Enum.map(mine(state, act), &{&1, stage(&1, act)})

    failed =
      for {machine, :failed} <- machines,
          do: "#{machine.name}: #{machine.why || "It runs the old build."}"

    cond do
      # The updater starts after the page, so it knows no machine for a moment after a restart.
      state.machines == [] -> :going
      Enum.any?(machines, &(elem(&1, 1) == :going)) -> :going
      failed != [] -> {:error, "The update did not go through. #{Enum.join(failed, " ")}"}
      machines == [] -> {:error, "#{listed(act["machines"])}: not linked any more."}
      true -> {:done, Enum.map_join(machines, " ", &ended/1), @path}
    end
  end

  defp stage(%{stage: stage}, _act) when stage in [:next, :updating], do: :going
  defp stage(%{stage: stage}, _act) when stage in [:failed, :asks, :by_hand], do: :failed
  defp stage(%{stage: :offline}, _act), do: :offline

  # A build that came out since is a new offer.
  defp stage(%{runs: runs}, act),
    do: if(Wish.newer?(act["version"], runs), do: :failed, else: :done)

  defp ended({%{name: name}, :offline}), do: "#{name} is off and updates when it is back."
  defp ended({%{name: name, runs: runs}, :done}), do: "#{name} runs #{runs}."

  defp listed([name]), do: name
  defp listed(names), do: Enum.join(Enum.drop(names, -1), ", ") <> " and " <> List.last(names)
end
