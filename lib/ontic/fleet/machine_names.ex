defmodule Ontic.Fleet.MachineNames do
  @moduledoc """
  Which machine an agent means by a name (ontic.access.req.machine_names).

  Each machine has its own names for the others, so a name that an agent wrote is one of the
  machine it runs on. A snapshot brings these names with the id of the machine each stands for,
  and the id alone says which one it is here. A machine that only connects here says its id on the
  stream it opens, since this one may have no snapshot of it (`Ontic.Fleet.Line`).
  """
  alias Ontic.Fleet.{Line, Store}
  alias Ontic.Instances

  @doc """
  The names on this machine, its own among them, with the id of each machine, for a link that
  serves `one` domain, or both with nil. A machine whose id is not known yet is left out.
  """
  @spec json(:work | :personal | nil) :: %{String.t() => Ecto.UUID.t()}
  def json(one) do
    peers =
      for %{name: name, allowed_domains: domains} = peer <- Store.list(),
          one == nil or one in domains,
          id = of(peer),
          into: %{},
          do: {name, id}

    Map.put(peers, Instances.name(), Instances.local!().id)
  end

  @doc "The id of the machine that this one calls `name`, or nil while it is not known."
  @spec id(String.t()) :: Ecto.UUID.t() | nil
  def id(name) do
    if name == Instances.name(),
      do: Instances.local!().id,
      else: with(%{} = peer <- Store.get(name), do: of(peer))
  end

  @doc """
  The machine that `name` stands for in words from the linked machine `from`, or from this one
  with nil: `:here`, `{:linked, its name here}`, or nil for one that this machine does not know.
  """
  @spec find(String.t(), String.t() | nil) :: :here | {:linked, String.t()} | nil
  def find(name, nil) do
    cond do
      name == Instances.name() -> :here
      Store.get(name) -> {:linked, name}
      true -> nil
    end
  end

  def find(name, from) do
    case Store.get(from) do
      %{snapshot: %{"machines" => %{} = names}} -> by_id(names[name])
      # An older Ontic says only what it calls itself.
      %{snapshot: %{"instance" => ^name}} -> {:linked, from}
      _unknown -> nil
    end
  end

  defp by_id("" <> _ = id) do
    if id == Instances.local!().id,
      do: :here,
      else: Enum.find_value(Store.list(), &if(of(&1) == id, do: {:linked, &1.name}))
  end

  defp by_id(_none), do: nil

  defp of(%{snapshot: %{"instance_id" => "" <> _ = id}}), do: id
  defp of(%{name: name}), do: Line.id(name)
end
