defmodule Ontic.Evals.Auto do
  @moduledoc """
  Which machine takes the runs of a planned experiment when the owner picks Auto
  (ontic.evals.auto_machine).

  `Ontic.Fleet.Scheduler` orders the machines, as for a worker that is spread on purpose. Each
  linked one in that order is asked whether it would take the runs, and says so itself. Nothing
  starts and nothing is kept: the caller places the experiment and shows the answer first.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Evals.{Elsewhere, Experiment, Experiments, Guests, Trial}
  alias Ontic.Fleet.{Remote, Store}
  alias Ontic.Fleet.Scheduler.Picks
  alias Ontic.{Instances, Repo}
  alias Ontic.Ops.Capacity
  alias Ontic.Workers.Admission

  @typedoc """
  `room?` is false when no machine has room, and then `machine` is this one. `refused` says why
  each machine that was asked first does not take the runs.
  """
  @type pick :: %{
          machine: String.t(),
          why: String.t(),
          room?: boolean(),
          refused: [String.t()]
        }

  @doc "Picks a machine for `experiment` as things are now. It asks linked machines, so it can take seconds."
  @spec pick(Experiment.t()) :: pick()
  def pick(%Experiment{} = experiment) do
    here = here()
    lack = lack(here)
    {linked, older} = linked(experiment)
    start = %{work: :heavy, how: :spread, stays: if(!lack, do: short(experiment))}
    # Its own id, so the look leaves no count behind, whatever comes of it.
    id = Ecto.UUID.generate()
    order = Picks.choose(id, here, linked, start)
    Picks.drop(id)

    {name, refused} = first(order, here.name, experiment)

    %{
      machine: name,
      why: why(name, start.stays, here, lack, linked, refused),
      room?: name != here.name or lack == nil,
      refused: older ++ refused
    }
  end

  # This machine stands in every order, and its turn ends it.
  defp first(order, here, experiment) do
    Enum.reduce_while(order, {here, []}, fn
      {^here, _why}, {_none, refused} ->
        {:halt, {here, refused}}

      {name, _why}, {_none, refused} ->
        case Elsewhere.room(%{experiment | machine: name}) do
          :ok -> {:halt, {name, refused}}
          {:no, why} -> {:cont, {here, refused ++ [why]}}
        end
    end)
  end

  defp here do
    %{
      name: Instances.name(),
      capacity: Capacity.current(),
      cpu_before: Capacity.cpu_before(),
      places: Guests.free_places(),
      read_at: System.system_time(:millisecond)
    }
  end

  # The machines that can take the runs, and why Auto leaves out those that cannot be asked.
  defp linked(experiment) do
    {asked, older} =
      for({name, nil} <- Elsewhere.machines(experiment), do: Store.get(name))
      |> Enum.split_with(&match?(%{snapshot: %{"capabilities" => %{"eval_room" => true}}}, &1))

    {Enum.map(asked, &machine/1),
     Enum.map(older, &"#{&1.name} runs an older Ontic, so Auto cannot ask it.")}
  end

  defp machine(%{name: name} = peer) do
    out = from t in Trial, where: t.machine == ^name and t.status in [:waiting, :running]

    %{
      name: name,
      capacity: Remote.capacity(peer),
      places: Elsewhere.at_once(name) - Repo.aggregate(out, :count),
      read_at: System.system_time(:millisecond)
    }
  end

  # A result waits over there until this machine looks. For a short run that is most of its time.
  defp short(experiment) do
    ms = Experiments.usual_ms(experiment)

    if ms && Elsewhere.until_fetched(ms) >= 2 * ms,
      do: "These runs are short, so they end sooner on this machine."
  end

  # What `here` lacks for the runs, or nil.
  defp lack(%{places: places}) when places <= 0, do: :place
  defp lack(%{capacity: capacity}), do: Admission.short(capacity)

  defp why(name, stays, %{name: name}, _lack, _linked, _refused) when is_binary(stays), do: stays

  defp why(name, _stays, %{name: name}, :place, _linked, _refused),
    do: "The runs wait on #{name} until a place is free."

  defp why(name, _stays, %{name: name}, "" <> _ = lack, _linked, _refused),
    do: "#{name} is short of #{lack}, so the runs may take longer there."

  defp why(name, _stays, %{name: name}, nil, [], _refused),
    do: "No linked machine can take these runs."

  # Without a reading there is nothing to compare, only that it takes them.
  defp why(name, _stays, here, _lack, linked, refused) do
    picked = Enum.find([here | linked], &(&1.name == name))

    if refused == [] and picked.capacity.free_cores != nil,
      do: "#{name} has the most free capacity now.",
      else: "#{name} has room."
  end
end
