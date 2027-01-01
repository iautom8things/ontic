defmodule Ontic.Fleet.Reach do
  @moduledoc """
  Why a linked machine is out of reach, in plain words
  (ontic.platform.fleet_reason). The store keeps the last line ssh gave, and
  `Ontic.Fleet.SshWords` says it.
  """
  alias Ontic.Fleet.{Restarting, SshWords, Store}

  @doc """
  Why `peer` is offline, or nil while it is not or nothing failed yet. A machine that runs
  without its database (`Ontic.Repo.Watch`) says so, and is not called offline. One that
  restarts on purpose says that (`Ontic.Fleet.Restarting`).
  """
  @spec why(map() | nil) :: String.t() | nil
  def why(peer),
    do: if(Restarting.now?(peer), do: "#{peer.name} is restarting.", else: failed(peer))

  defp failed(%{enabled: false}), do: nil

  defp failed(%{database_gone: %DateTime{} = since, name: name} = peer) do
    hand =
      if peer[:database_hand], do: " Ontic could not bring it back, so it needs a hand there."

    "#{name}'s database has not answered since #{Ontic.Stamp.stamp(since)}.#{hand}"
  end

  defp failed(%{status: :offline, error: line, name: name}) when is_binary(line),
    do: SshWords.words(line, name)

  defp failed(_peer), do: nil

  @doc "Why the machine called `name` is offline, or `otherwise` when nothing is known."
  @spec why(String.t(), String.t()) :: String.t()
  def why(name, otherwise), do: why(Store.get(name)) || otherwise

  @doc """
  Why `name` takes no act from here: its line only reads, else `older`, the words for one that runs
  an older Ontic.
  """
  @spec no_acts(String.t(), String.t()) :: String.t()
  def no_acts(name, older) do
    if Store.reads_only?(name),
      do: "#{name} only connects to this machine. Do that there.",
      else: older
  end

  @doc "That `name` is out of reach or restarts, or that its database does not answer."
  @spec away(String.t()) :: String.t()
  def away(name) do
    case Store.get(name) do
      %{database_gone: %DateTime{}} = peer -> why(peer)
      peer -> if Restarting.now?(peer), do: why(peer), else: "#{name} is out of reach."
    end
  end
end
