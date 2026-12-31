defmodule Ontic.Fleet.Shown do
  @moduledoc """
  The linked machines as the owner's pages read them (ontic.domains.req.uneven_link): with the
  domains that the machine that answers allows, whatever the entry here says
  (`Ontic.Fleet.Served`). So `Ontic.Fleet.Store` can hold rows here that agents may not hear
  of, and `agents/1` says which domains they may.
  """
  alias Ontic.Fleet.{Served, Store}

  @doc "The linked machines."
  @spec list() :: [Store.peer()]
  def list, do: Enum.map(Store.list(), &peer/1)

  @doc "The linked machine `name`, or nil."
  @spec get(String.t()) :: Store.peer() | nil
  def get(name), do: with(%{} = peer <- Store.get(name), do: peer(peer))

  @doc "`peer` with the domains that its own machine allows here."
  @spec peer(peer) :: peer when peer: map()
  def peer(%{name: name, allowed_domains: _} = peer) do
    case Served.theirs(name) do
      nil -> peer
      domains -> %{peer | allowed_domains: domains}
    end
  end

  def peer(peer), do: peer

  @doc "The domains that agents have over the link to `name`, none when it is not in the fleet."
  @spec agents(String.t()) :: [Served.domain()]
  def agents(name), do: Served.both(name, Store.domains(name) || [])
end
