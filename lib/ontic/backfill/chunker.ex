defmodule Ontic.Backfill.Chunker do
  @moduledoc """
  Groups an archive's records into chunks by a token budget
  (ontic.backfill.chunks_by_token_budget). Chunks hold consecutive records,
  each record falls in exactly one chunk, and no chunk measures more than the
  budget unless it holds a single record. The records come from
  `Ontic.Backfill.Records`, which already skipped compaction summaries.
  """
  alias Ontic.Backfill.Records

  @doc """
  The chunks of `records` under `budget` tokens, in order, each
  `%{records: records, tokens: n}`.
  """
  @spec chunk([Records.record()], pos_integer()) :: [
          %{records: list(), tokens: non_neg_integer()}
        ]
  def chunk(records, budget) do
    records
    |> Enum.reduce([], fn record, acc ->
      case acc do
        [%{tokens: used} = open | done] when used + record.tokens <= budget ->
          [%{open | records: [record | open.records], tokens: used + record.tokens} | done]

        _ ->
          [%{records: [record], tokens: record.tokens} | acc]
      end
    end)
    |> Enum.reverse()
    |> Enum.map(&%{&1 | records: Enum.reverse(&1.records)})
  end
end
