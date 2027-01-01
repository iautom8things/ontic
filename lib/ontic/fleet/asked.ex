defmodule Ontic.Fleet.Asked do
  @moduledoc """
  A machine that only connects here, as a card has to know it (ontic.platform.open_line).

  With "May connect here" off for this machine it lets no snapshot of itself be read. So
  `Ontic.Fleet.Store` holds it as offline and knows nothing of it, although its event stream is
  open. It still answers questions on that stream. What it says stands in for the snapshot in
  the map that `peer/2` gives, and is not kept.
  """
  alias Ontic.Fleet.Line
  alias Ontic.Instances

  @wait_ms to_timeout(second: 5)

  @doc """
  `peer` of the fleet store with what it says now, when it only connects here and its snapshot
  is not read. Every other one comes back as it is, also one that does not answer. An older Ontic
  does not know the question and comes back online with an empty snapshot. `:refused` has the
  words of one that does not let this machine ask. It can wait 5 seconds.
  """
  @spec peer(map(), :work | :personal) :: map()
  def peer(%{status: :online} = peer, _domain), do: peer

  def peer(peer, domain) do
    if Instances.connects?(peer) do
      case Line.ask(peer.name, domain, {"machine", %{}}, @wait_ms) do
        {:ok, 200, %{} = said} -> says(peer, said)
        {:ok, _refused, %{"error" => why}} when is_binary(why) -> Map.put(peer, :refused, why)
        {:error, :outdated} -> says(peer, %{})
        _no_answer -> peer
      end
    else
      peer
    end
  end

  # The entry of one that only connects here says `enabled: false`, and the readers of a snapshot
  # pass over such a peer.
  defp says(peer, said), do: Map.merge(peer, %{status: :online, enabled: true, snapshot: said})
end
