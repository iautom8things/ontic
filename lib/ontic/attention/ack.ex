defmodule Ontic.Attention.Ack do
  @moduledoc """
  The owner settled a bw or Slack row on home: its kind, its key (board and
  ticket id, or the Slack channel or DM id) and the newest marker the row
  showed (ontic.attention.acks_through_ledger). One row per kind and key,
  moved forward by each later settle. It holds pointers, never the ticket's
  or the message's text.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema,
    system_only: [:kind, :key, :marker],
    topics: ["attention"]

  alias Ontic.Repo

  @type t :: %__MODULE__{}

  schema "attention_acks" do
    field :kind, Ecto.Enum, values: [:bw, :slack]
    field :key, :string
    field :marker, :string
    timestamps()
  end

  @doc "Every ack, as `{kind, key} => marker`."
  @spec by_key() :: %{{:bw | :slack, String.t()} => String.t()}
  def by_key, do: Map.new(Repo.all(__MODULE__), &{{&1.kind, &1.key}, &1.marker})

  @doc """
  Whether an ack in `acks` (`by_key/0`) settles the row of `kind` and
  `key` that shows `marker` (ontic.attention.ack_until_newer_marker): a bw
  row while its ticket shows the marker they settled it at, a Slack row until
  a newer message comes.
  """
  @spec settles?(map(), :bw | :slack, String.t(), String.t()) :: boolean()
  def settles?(acks, kind, key, marker) do
    case Map.fetch(acks, {kind, key}) do
      :error -> false
      {:ok, acked} when kind == :slack -> ts(marker) <= ts(acked)
      {:ok, acked} -> acked == marker
    end
  end

  # Slack ts strings compare as seconds, then the fraction. An empty marker is the oldest.
  defp ts(marker) do
    case String.split(to_string(marker), ".", parts: 2) do
      [secs, frac] -> {int(secs), int(String.pad_trailing(frac, 6, "0"))}
      [secs] -> {int(secs), 0}
    end
  end

  defp int(text) do
    case Integer.parse(text) do
      {n, _rest} -> n
      :error -> 0
    end
  end
end
