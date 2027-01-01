defmodule Ontic.Fleet.Restarting do
  @moduledoc """
  Which linked machines said that they restart (ontic.platform.fleet_restarting).

  An Ontic that stops in order says so before its links close: as the event `restarting` on
  each stream a linked machine reads here, and with a `POST /peer/v1/restarting` to each machine
  it connects to itself. The pages then say that it is restarting where they would call it offline.

  That holds until the machine is back, and for 10 minutes at most. Then it is offline as any other.
  """
  alias Ontic.Fleet.{Line, Peer, Store}
  alias Ontic.Instances

  @most_ms to_timeout(minute: 10)

  @doc "The linked machine `name` said that it restarts."
  @spec said(String.t()) :: :ok
  def said(name) do
    at = DateTime.utc_now()
    put(name, at)
    {:ok, _timer} = :timer.apply_after(@most_ms, __MODULE__, :over, [name, at])
    :ok
  end

  @doc "The linked machine `name` is back."
  @spec back(String.t()) :: :ok
  def back(name), do: if(said_at(name), do: put(name, nil), else: :ok)

  @doc false
  # The time of what it said at `at` is over. What it said later has a time of its own.
  @spec over(String.t(), DateTime.t()) :: :ok
  def over(name, at), do: if(said_at(name) == at, do: put(name, nil), else: :ok)

  @doc "Whether `peer`, one of `Ontic.Fleet.Store`'s, is out of reach because it restarts."
  @spec now?(map() | nil) :: boolean()
  def now?(%{restarting: %DateTime{}} = peer), do: peer[:database_gone] == nil and gone?(peer)
  def now?(_peer), do: false

  # One that only connects to this machine is there while its stream is open.
  defp gone?(%{enabled: false} = peer),
    do: Instances.connects?(peer) and not Line.open?(peer.name)

  defp gone?(peer), do: peer[:status] in [:offline, :degraded]

  defp said_at(name), do: with(%{} = peer <- Store.get(name), do: peer[:restarting])

  defp put(name, at) do
    Store.update(name, &Map.put(&1, :restarting, at))
    Phoenix.PubSub.broadcast(Ontic.PubSub, Peer.topic(), {:fleet_changed, name, :status})
  end
end
