defmodule Ontic.Bw.Bridge.Intent do
  @moduledoc "The title sent on a link whose outcome has yet to be confirmed."
  use Ontic, :schema

  schema "bw_bridge_intents" do
    field :link_id, Ecto.UUID
    field :title, :string
  end

  def pending(link_id), do: Ontic.Repo.get_by(__MODULE__, link_id: link_id)
end
