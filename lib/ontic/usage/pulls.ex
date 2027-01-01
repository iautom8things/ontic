defmodule Ontic.Usage.Pulls do
  @moduledoc """
  What pull requests used at API prices (ontic.usage.pulls), by the sessions that
  `Ontic.Usage.WorkLinks` has for them.

  The conversation of such a session counts, with its helpers, for the time in which it worked on
  the pull request. What a conversation that leads a project uses is for that project, also while
  it reviews or merges one.
  """
  import Ecto.Query
  import Ontic.Repo.Dialect, only: [one_of: 2]

  alias Ontic.{Helpers, Repo}
  alias Ontic.Threads.Lineage
  alias Ontic.Usage.{Entries, Spend, WorkLinks}

  @typedoc """
  `usd` is the price of the tokens that have one, `unpriced` counts the others, and `away` the
  helpers on other machines, which are not in it. `opened` is the price when it was opened, nil
  when that is not known.
  """
  @type t :: %{
          usd: float(),
          opened: float() | nil,
          unpriced: non_neg_integer(),
          away: non_neg_integer()
        }

  @doc """
  The price of each of `pulls`, without those that have none. `opts` are those of
  `Ontic.Threads.Lineage.conversations/2`.
  """
  @spec prices([WorkLinks.pull()], keyword()) :: %{WorkLinks.pull() => t()}
  def prices(pulls, opts \\ []) do
    links = WorkLinks.of(pulls)
    opened = for %{event: :opened} = link <- links, into: %{}, do: {WorkLinks.pull(link), link.at}
    workers = for %{session_id: "" <> _ = id} <- links, uniq: true, do: id

    conversations =
      for {key, ids} <- Lineage.conversations(workers, opts), not Lineage.leads?(key), do: ids

    ids = Enum.concat(conversations)
    log = WorkLinks.log(ids)
    used = ids |> used() |> Enum.group_by(& &1.session_id)

    uses =
      for ids <- conversations,
          span <- spans(log, ids),
          span.pull in pulls,
          id <- ids,
          use <- used[id] || [],
          within?(use.at, span),
          do: {span.pull, use}

    for {pull, uses} <- Enum.group_by(uses, &elem(&1, 0), &elem(&1, 1)),
        %{usd: usd} = sum when usd > 0 <- [sum(uses, opened[pull])],
        into: %{},
        do: {pull, sum}
  end

  # The ends of the pull requests name no session.
  defp spans(log, ids),
    do: log |> Enum.filter(&(&1.session_id == nil or &1.session_id in ids)) |> WorkLinks.spans()

  defp within?(at, %{from: from, to: to}),
    do: (from == nil or not before?(at, from)) and (to == nil or before?(at, to))

  defp before?(at, other), do: DateTime.compare(at, other) == :lt

  defp used(ids) do
    nothing = %{usd: 0.0, unpriced: 0, away: 0}

    entries =
      for entry <- Entries.of(ids) do
        price =
          case Entries.price(entry) do
            {:ok, usd} -> %{usd: usd}
            :unknown -> %{unpriced: Entries.tokens(entry)}
          end

        Map.merge(nothing, Map.merge(price, %{session_id: entry.session_id, at: entry.bucket_at}))
      end

    away =
      from h in Helpers.Away,
        where: one_of(h.parent_session_id, ^ids) and not is_nil(h.session_id),
        select: %{session_id: h.parent_session_id, at: h.inserted_at}

    entries ++ for(row <- Repo.all(away), do: Map.merge(nothing, Map.put(row, :away, 1)))
  end

  defp sum(uses, opened) do
    total = fn uses, field, zero -> Enum.reduce(uses, zero, &(&1[field] + &2)) end

    %{
      usd: total.(uses, :usd, 0.0),
      opened: opened && uses |> Enum.filter(&before?(&1.at, opened)) |> total.(:usd, 0.0),
      unpriced: total.(uses, :unpriced, 0),
      away: total.(uses, :away, 0)
    }
  end

  @doc "Adds up what two machines know of one pull request."
  @spec join(t(), t()) :: t()
  def join(one, other) do
    Map.merge(one, other, fn
      :opened, a, b -> if a || b, do: (a || 0.0) + (b || 0.0)
      _field, a, b -> a + b
    end)
  end

  @doc "What a price leaves out, in small words, or nil when it has all of it."
  @spec left_out(t()) :: String.t() | nil
  def left_out(%{unpriced: unpriced, away: away}),
    do: Spend.left_out(%{unpriced: unpriced, away: %{helpers: away, workers: 0}})
end
