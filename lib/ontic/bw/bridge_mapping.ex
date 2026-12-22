defmodule Ontic.Bw.BridgeMapping do
  @moduledoc "The external issue linked to one board ticket in a tracker."
  use Ontic, :schema

  alias Ontic.Bw.TicketKey
  alias Ontic.Repo

  schema "bw_bridge_mappings" do
    field :ticket_key_id, Ecto.UUID
    field :tracker, :string
    field :external_id, :string
  end

  def link(%TicketKey{id: id}, tracker, external_id) do
    %__MODULE__{ticket_key_id: id, tracker: tracker, external_id: external_id}
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.unique_constraint([:ticket_key_id, :tracker])
    |> Repo.insert()
  end

  def lookup(%TicketKey{id: id}, tracker),
    do: Repo.get_by(__MODULE__, ticket_key_id: id, tracker: tracker)
end
