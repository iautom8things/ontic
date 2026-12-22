defmodule Ontic.Bw.Bridge.Link do
  @moduledoc "A tracker issue on one board. Keep unlinked rows so polling cannot recreate them."
  use Ontic, :schema

  schema "bw_bridge_links" do
    field :board_uuid, Ecto.UUID
    field :domain, Ecto.Enum, values: [:work, :personal]
    field :tracker, :string
    field :external_id, :string
    field :mapping_id, Ecto.UUID
    field :baseline, :string
    field :approved, :boolean, default: false
    field :unlinked, :boolean, default: false
  end

  def active(board_uuid) do
    import Ecto.Query

    Ontic.Repo.all(
      from l in __MODULE__,
        where: l.board_uuid == ^board_uuid and not l.unlinked and not is_nil(l.mapping_id)
    )
  end
end
