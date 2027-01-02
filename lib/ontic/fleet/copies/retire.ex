defmodule Ontic.Fleet.Copies.Retire do
  @moduledoc """
  The end of a temporary machine, on the machine that keeps its copies
  (ontic.platform.copy_retire). The owner's tap asks that machine first
  (`OnticWeb.LinkedTeardown`), and it answers retired only when nothing would be lost that the
  owner did not agree to. Then `keep/2` writes it here and switches the link off both ways, and
  `OnticWeb.Peer.PeerAuth` refuses that machine. Nothing is deleted on either side.

  Switching the link on again undoes it. The next run with that machine tells it so (`undo/1`).
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Fleet.Copies.{Archive, Kept}
  alias Ontic.Fleet.{Links, Peer}
  alias Ontic.Jobs.KeptThreads
  alias Ontic.Projects.Instance
  alias Ontic.Repo
  alias OnticWeb.LinkedTeardown

  @doc "Writes that `machine` is retired and switches its link off: both or none. Once is enough."
  @spec keep(String.t(), DateTime.t()) :: :ok | {:error, String.t()}
  def keep(machine, at) do
    done =
      Repo.transaction(fn ->
        {count, _rows} = Repo.update_all(row(machine), set: [retired_at: at])

        with 1 <- count,
             {:ok, _job} <- KeptThreads.start(machine),
             :ok <- Links.switch_off(machine) do
          :ok
        else
          0 -> Repo.rollback("This machine has no link to #{machine}.")
          {:error, why} -> Repo.rollback(why)
        end
      end)

    with {:ok, :ok} <- done do
      :ok = Links.reconnect(machine)
      # Its own process ended and tells no page any more.
      Phoenix.PubSub.broadcast(Ontic.PubSub, Peer.topic(), {:fleet_changed, machine, :status})
    end
  end

  @doc "When `machine` was retired, or nil, also when its link was switched on again."
  @spec at(String.t()) :: DateTime.t() | nil
  def at(machine), do: if(not Links.on?(machine), do: written(machine))

  @doc "The retired machines, the last one first, each with how many of its sessions are kept here."
  @spec all() :: [%{name: String.t(), at: DateTime.t(), sessions: non_neg_integer()}]
  def all do
    retired =
      Repo.all(
        from i in Instance,
          where: not i.self and not is_nil(i.retired_at),
          order_by: [desc: i.retired_at, asc: i.name],
          select: %{name: i.name, at: i.retired_at}
      )
      |> Enum.reject(&Links.on?(&1.name))

    names = Enum.map(retired, & &1.name)

    sessions =
      from(k in Kept,
        where: k.machine in ^names and k.kind == "session",
        group_by: k.machine,
        select: {k.machine, count(k.key)}
      )
      |> Repo.all()
      |> Map.new()

    for one <- retired, do: Map.put(one, :sessions, Map.get(sessions, one.name, 0))
  end

  @doc "The linked machines `peers` without the retired ones. Only one whose link is off can be one."
  @spec without([peer]) :: [peer] when peer: map()
  def without(peers) do
    off = for %{enabled: false, name: name} <- peers, not Links.on?(name), do: name

    retired =
      if off == [],
        do: [],
        else:
          Repo.all(
            from i in Instance,
              where: i.name in ^off and not i.self and not is_nil(i.retired_at),
              select: i.name
          )

    Enum.reject(peers, &(&1.name in retired))
  end

  @doc "Tells a machine whose link is on again that it is not retired. A later run tries again."
  @spec undo(String.t()) :: :ok
  def undo(machine) do
    # The entry and not what is connected, since `keep/2` writes it together with the record.
    with %DateTime{} <- written(machine),
         true <- Links.on?(machine),
         :ok <- Archive.hide(machine),
         {:ok, %{state: :off}} <- LinkedTeardown.ask(machine, %{"set" => "stop"}) do
      Repo.update_all(row(machine), set: [retired_at: nil])
    end

    :ok
  end

  defp written(machine), do: Repo.one(from i in row(machine), select: i.retired_at)
  defp row(machine), do: from(i in Instance, where: i.name == ^machine and not i.self)
end
