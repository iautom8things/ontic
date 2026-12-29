defmodule Ontic.Attention.Ack do
  @moduledoc """
  The owner settled a bw row on home: its kind, its key (board and ticket
  id) and the newest marker the row showed
  (ontic.attention.acks_through_ledger). One row per kind and key, moved
  forward by each later settle. It holds pointers, never the ticket's text.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    system_only: [:kind, :key, :marker],
    topics: ["attention"]

  import Ecto.Query, only: [from: 2]

  alias Ontic.Repo

  @type t :: %__MODULE__{}

  schema "attention_acks" do
    # Older releases also settled Slack rows. Those records stay readable.
    field :kind, Ecto.Enum, values: [:bw, :slack]
    field :key, :string
    field :marker, :string
    timestamps()
  end

  @doc "Every ack of a bw row, as `{:bw, key} => marker`."
  @spec by_key() :: %{{:bw, String.t()} => String.t()}
  def by_key,
    do: Map.new(Repo.all(from a in __MODULE__, where: a.kind == :bw), &{{:bw, &1.key}, &1.marker})

  @doc """
  Whether an ack in `acks` (`by_key/0`) settles the row of `kind` and
  `key` that shows `marker` (ontic.attention.ack_until_newer_marker):
  while its ticket shows the marker they settled it at.
  """
  @spec settles?(map(), :bw, String.t(), String.t()) :: boolean()
  def settles?(acks, :bw, key, marker), do: Map.fetch(acks, {:bw, key}) == {:ok, marker}
end
