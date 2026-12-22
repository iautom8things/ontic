defmodule Ontic.Ontology.MergeRejection do
  @moduledoc """
  A pair of nodes the owner said are not the same thing ("Keep separate" on a
  proposed merge), so the near-match review list never offers it again.
  The lower id is always `node_a_id`.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema

  @type t :: %__MODULE__{}

  schema "node_merge_rejections" do
    field :node_a_id, Ecto.UUID
    field :node_b_id, Ecto.UUID
    timestamps()
  end

  @doc "The pair in stored order: the lower id first."
  @spec ordered(String.t(), String.t()) :: {String.t(), String.t()}
  def ordered(a, b) do
    {:ok, a_bin} = Ecto.UUID.dump(a)
    {:ok, b_bin} = Ecto.UUID.dump(b)
    if a_bin < b_bin, do: {a, b}, else: {b, a}
  end
end
