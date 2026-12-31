defmodule Ontic.Fleet.ManagedLinks do
  @moduledoc """
  Writes into peers.json, once, which linked machines manage this one
  (ontic.decision.one_shared_project).

  Until now a link for one domain managed this machine as long as nothing of the other domain was
  here, so the right went away with the first such row. Now the entry of each link says it. The
  first start on this Ontic gives every link what it could do until then. It runs before the
  endpoints open, and a list where one entry says it already is left alone.
  """

  alias Ontic.{HostFiles, Instances}
  alias OnticWeb.Peer.Scope

  require Logger

  @field "whole_machine"

  def child_spec(_opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, []}}

  @doc "Runs `settle/0` as a step of the start. No process stays."
  @spec start_link() :: :ignore
  def start_link do
    settle()
    :ignore
  end

  @doc "Gives each link the flag it should have, when no entry has one. A failure leaves all as it was."
  @spec settle() :: :ok
  def settle do
    path = Instances.peers_path()

    with {:ok, [_ | _] = entries} <- HostFiles.read_json(path, []),
         false <- Enum.any?(entries, &(is_map(&1) and is_map_key(&1, @field))),
         {:error, why} <-
           HostFiles.update_json(path, [], &{:ok, Enum.map(&1, fn e -> put(e) end)}) do
      Logger.warning("Which machines manage this one was not saved: #{inspect(why)}")
    end

    :ok
  rescue
    error ->
      Logger.warning("Which machines manage this one was not saved: #{Exception.message(error)}")
  end

  defp put(%{"allowed_domains" => domains} = entry) when is_list(domains) do
    served = for domain <- [:work, :personal], to_string(domain) in domains, do: domain
    Map.put(entry, @field, Scope.sees_all?(served))
  end

  defp put(unread), do: unread
end
