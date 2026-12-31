defmodule Ontic.Ontology.Sync.Held do
  @moduledoc """
  A fact the secret scan stopped, with the mark it had then. It stays home and is not
  scanned again while it has that mark (`Ontic.Ontology.Sync.export/2`). `rule` names what
  stopped it, never the text. A row from before the rule was kept does not count, so its fact
  is scanned once more.
  """
  use Ecto.Schema

  import Ecto.Query, only: [from: 2]

  @primary_key {:fact_id, Ecto.UUID, autogenerate: false}
  schema "fact_sync_held" do
    field :mark, :string
    field :rule, :string
  end

  @doc "The rows that count."
  @spec known() :: Ecto.Query.t()
  def known, do: from(h in __MODULE__, where: not is_nil(h.rule))
end
