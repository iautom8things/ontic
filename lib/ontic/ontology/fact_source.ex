defmodule Ontic.Ontology.FactSource do
  @moduledoc """
  One fact citing one source, with an excerpt of at most 280 characters.
  Postgres refuses a longer excerpt on every path. Its `char_length` counts
  codepoints, so `cap/1` counts them too.
  """
  use Ontic, :schema

  use Ontic.Ledger.Schema, agent_writable: [:excerpt], topics: [:project, "fact_sources:global"]

  @type t :: %__MODULE__{}

  @max_excerpt 280

  schema "fact_sources" do
    belongs_to :fact, Ontic.Ontology.Fact
    belongs_to :source, Ontic.Ontology.Source
    field :proposal_id, Ecto.UUID
    field :excerpt, :string
    field :project_id, Ecto.UUID
    timestamps(updated_at: false)
  end

  @doc "The longest excerpt stored, in characters (codepoints)."
  def max_excerpt, do: @max_excerpt

  @doc """
  An excerpt cut to at most 280 codepoints, at a grapheme boundary, so an
  emoji or an accented letter is kept whole or left out.
  """
  @spec cap(String.t() | nil) :: String.t() | nil
  def cap(nil), do: nil
  def cap(excerpt), do: take(excerpt, @max_excerpt, [])

  defp take(rest, budget, kept) do
    with {grapheme, rest} <- String.next_grapheme(rest),
         size = grapheme |> String.codepoints() |> length(),
         true <- size <= budget do
      take(rest, budget - size, [kept | grapheme])
    else
      _end_or_full -> IO.iodata_to_binary(kept)
    end
  end
end
