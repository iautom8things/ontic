defmodule Ontic.Updates.Callers do
  @moduledoc """
  The machines that only connect to this one, for an update that a card offers here
  (`Ontic.Cards.Act.UpdateMachines`).

  This machine cannot have them do anything. But one of them may reach all that the card names,
  this machine among them, and its own Update does the rest. Each one says in its snapshot,
  or when it is asked (`Ontic.Fleet.Asked`), which machines it updates
  (`Ontic.Updates.Everywhere.here/0`).
  """
  alias Ontic.Fleet.{Asked, Line, Remote, Store}
  alias Ontic.Instances
  alias Ontic.Updates.{FleetPicture, Updater}

  @type caller :: %{
          name: String.t(),
          runs: String.t(),
          newest: String.t() | nil,
          files?: boolean(),
          reaches: [Ecto.UUID.t()] | nil
        }

  @doc "What each of them says now. One that lets no snapshot be read is asked, all at once."
  @spec peers() :: [map()]
  def peers do
    Store.list()
    |> Enum.filter(&Instances.connects?/1)
    |> Task.async_stream(&Asked.peer(&1, hd(&1.allowed_domains)), timeout: :infinity)
    |> Enum.map(fn {:ok, peer} -> peer end)
  end

  @doc """
  Those of `peers/0` that are online and have an updater. `files?` says that release files wait
  there for the owner, and `reaches` is nil from an older Ontic, which does not say.
  """
  @spec list([map()]) :: [caller()]
  def list(peers) do
    for peer <- peers,
        not Remote.down?(peer),
        status = Remote.updates(peer) do
      %{
        name: peer.name,
        runs: Updater.name(status.runs),
        newest: FleetPicture.knows(status),
        files?: match?(%{why: :approval}, status.waiting),
        reaches: (Remote.update_there(peer) || %{})["reaches"]
      }
    end
  end

  @doc "The names of those of `callers` that update every machine of `names`."
  @spec takers([caller()], [String.t()]) :: [String.t()]
  def takers(callers, names) do
    wanted = Enum.map(names, &id/1)

    for %{name: name, reaches: [_ | _] = reaches} <- callers,
        nil not in wanted and wanted -- reaches == [],
        do: name
  end

  @doc "The id of the machine that is called `name` here, or nil while it is not known."
  @spec id(String.t()) :: Ecto.UUID.t() | nil
  def id(name) do
    if name == Instances.name(),
      do: Instances.local!().id,
      else:
        with(
          %{snapshot: %{"instance_id" => id}} <- Store.get(name),
          do: id,
          else: (_unread -> Line.id(name))
        )
  end
end
