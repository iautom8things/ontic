defmodule Ontic.Ontology.Sync.Merge do
  @moduledoc """
  What two machines make of one fact that each of them holds, and of one statement that
  both wrote (ontic.ontology.req.fact_sync). Pure, and the same on every machine: the order
  does not matter, and a second time changes nothing.

  A state is what `Ontic.Ontology.Sync.Rows` reads: a map with

    * `life`: `rev`, `ended`, `retired_at`, `end_reason`, `valid_from`, `valid_to`,
      `replaced_by` and `qualifiers`. A fact in conflict reads as one that stands, since each
      machine sees a conflict for itself.
    * `review`: `rev`, `state` and `agent_changed`.
    * `sources`, `premises` and `beside` (the facts the owner kept next to this one), each a
      map by a key that is the same on every machine. These only grow.
    * `corrected_from`: the fact a correction landed here from, or nil. One that is set stays,
      and of two the smaller id does.
    * `twin_corrected`: whether that link stands on a fact that was merged into this one, which
      left its sources here. It does not travel, since each machine has both facts.
    * `here`: the `life` and `review` that count on this machine, for a fact that is here. They
      differ from those above while something waits for the owner (`here/2`).

  For `life` and `review` the higher `rev` wins, each for itself. At a tie, ended wins over
  standing and confirmed over unreviewed, and then the greater canonical text does.
  """

  @type state :: %{
          :id => String.t(),
          :at => String.t(),
          :life => map(),
          :review => map(),
          :sources => %{String.t() => map()},
          :premises => %{String.t() => map()},
          :beside => %{String.t() => true},
          :corrected_from => String.t() | nil,
          :twin_corrected => boolean(),
          optional(atom()) => term()
        }

  @reviews ~w(unreviewed corrected overridden confirmed)
  # What the owner stands by.
  @sure ~w(confirmed corrected)

  @doc "One fact as two machines hold it."
  @spec join(state(), state()) :: state()
  def join(%{id: id} = a, %{id: id} = b) do
    %{
      a
      | life: Enum.max_by([a.life, b.life], &life_rank/1),
        review: Enum.max_by([a.review, b.review], &review_rank/1),
        sources: Map.merge(a.sources, b.sources, fn _key, x, y -> max(x, y) end),
        premises: Map.merge(a.premises, b.premises, fn _key, x, y -> premise(x, y) end),
        beside: Map.merge(a.beside, b.beside),
        corrected_from: earliest(a.corrected_from, b.corrected_from),
        twin_corrected: a.twin_corrected or b.twin_corrected
    }
  end

  @doc """
  One statement that stands under two ids. The older fact stays, with the sources of both,
  and confirmed when one of them is. The newer one ends as merged into it. Answers
  `{older, newer}`.
  """
  @spec same_statement(state(), state()) :: {state(), state()}
  def same_statement(a, b) do
    [older, newer] = Enum.sort_by([a, b], &{&1.at, &1.id})

    ended =
      Map.merge(newer.life, %{
        rev: newer.life.rev + 1,
        ended: true,
        end_reason: "merged",
        replaced_by: older.id
      })

    review =
      if newer.review.state == "confirmed" and older.review.state != "confirmed",
        do: %{newer.review | rev: max(older.review.rev, newer.review.rev) + 1},
        else: older.review

    {%{
       older
       | review: review,
         sources: Map.merge(newer.sources, older.sources),
         twin_corrected:
           older.twin_corrected or newer.twin_corrected or newer.corrected_from != nil
     }, %{newer | life: ended}}
  end

  @doc """
  The fact of `ring` that stands again, when each of them ended as merged into the next and so
  the statement stands nowhere. `same_statement/2` only ends a newer fact in favour of an older
  one, so somebody ended an older one in favour of a newer one on purpose: the newest stands.
  """
  @spec stands_again([state()]) :: state()
  def stands_again(ring) do
    newest = Enum.max_by(ring, &{&1.at, &1.id})

    life =
      Map.merge(newest.life, %{
        rev: newest.life.rev + 1,
        ended: false,
        retired_at: nil,
        end_reason: nil,
        replaced_by: nil
      })

    %{newest | life: life}
  end

  @doc """
  The rows, each with what counts of its `state` on this machine under `here`.

  With `counts?` that is all of it. Without, a fact that the owner confirmed on another machine
  alone reads unreviewed here, and one they confirmed here stays as they confirmed it: it goes on
  when it ends there, and keeps its dates and qualifiers. It does end when another row says the
  same, since the statement then stands. That one reads confirmed, with the same dates and
  qualifiers.
  """
  @spec here([map()], boolean()) :: [map()]
  def here(rows, true),
    do: for(row <- rows, do: Map.put(row, :here, Map.take(row.state, [:life, :review])))

  def here(rows, false) do
    sure = for row <- rows, sure_here?(row.state[:here]), into: %{}, do: {statement(row), row}
    standing = Enum.filter(rows, &standing?(&1.state))
    standing = Enum.group_by(standing, &statement/1, & &1.state.id)

    for %{state: %{id: id} = state} = row <- rows do
      own = if sure_here?(state[:here]), do: row
      confirmed = own || sure[statement(row)]
      others = Map.get(standing, statement(row), []) -- [id]

      Map.put(row, :here, %{
        life: life_here(state, own, confirmed, others),
        review: review_here(state, state[:here], confirmed != nil)
      })
    end
  end

  # When a confirmed fact holds, and under which conditions, is part of what the owner confirmed.
  @terms [:valid_from, :valid_to, :qualifiers]

  defp life_here(%{life: life} = state, own, confirmed, others) do
    cond do
      standing?(state) and confirmed != nil ->
        Map.merge(life, Map.take(confirmed.state.here.life, @terms))

      own != nil and others == [] ->
        %{own.state.here.life | rev: life.rev}

      true ->
        life
    end
  end

  defp statement(row), do: Map.take(row, [:subject_id, :predicate, :object_key])

  defp sure_here?(nil), do: false
  defp sure_here?(%{life: life, review: review}), do: not ended?(life) and sure?(review)
  defp sure?(review), do: review.state in @sure

  defp review_here(%{review: said} = state, before, sure_here?) do
    back? = before != nil and standing?(state) and ended?(before.life)

    cond do
      standing?(state) and sure_here? ->
        cond do
          sure?(said) -> said
          sure_here?(before) -> %{before.review | rev: said.rev}
          true -> %{said | state: "confirmed", agent_changed: false}
        end

      before == nil or back? ->
        if sure?(said), do: %{said | state: "unreviewed", agent_changed: false}, else: said

      sure?(said) == sure?(before.review) ->
        said

      true ->
        %{before.review | rev: said.rev}
    end
  end

  @doc "The fact that this one was merged into, or nil."
  @spec merged_into(state()) :: String.t() | nil
  def merged_into(%{life: %{end_reason: "merged", replaced_by: id}}), do: id
  def merged_into(_state), do: nil

  @doc "Whether the fact stands."
  @spec standing?(state()) :: boolean()
  def standing?(%{life: life}), do: not ended?(life)

  @doc "All of a state that travels and can change, as 16 hex characters."
  @spec mark(state()) :: String.t()
  def mark(state) do
    premises = for {id, p} <- state.premises, do: [id, p.settled_at, p.retired_at]

    text =
      Jason.encode!(
        [
          life(state.life),
          review(state.review),
          state.sources |> Map.keys() |> Enum.sort(),
          Enum.sort(premises),
          state.beside |> Map.keys() |> Enum.sort()
        ] ++ if(link_lost?(state), do: ["corrected_from"], else: [])
      )

    :sha256 |> :crypto.hash(text) |> binary_part(0, 8) |> Base.encode16(case: :lower)
  end

  # A correction leaves a source that names the fact it corrected, so a fact with that source and
  # no link to it lost the link on the way. Only such a fact gets another mark, and with it is
  # fetched again. All others keep the mark that a release from before this gives them.
  defp link_lost?(%{corrected_from: nil, twin_corrected: false, sources: sources}) do
    Enum.any?(sources, &match?({_key, %{"locator" => %{"correction_of" => _ref}}}, &1))
  end

  defp link_lost?(_state), do: false

  defp life_rank(life),
    do: {life.rev, if(ended?(life), do: 1, else: 0), Jason.encode!(life(life))}

  defp review_rank(review) do
    {review.rev, Enum.find_index(@reviews, &(&1 == review.state)), Jason.encode!(review(review))}
  end

  defp ended?(life), do: life.ended or life.retired_at != nil

  # Settled or retired on one machine is so on both, since the earliest time.
  defp premise(a, b), do: Map.new(a, fn {key, at} -> {key, earliest(at, b[key])} end)

  defp earliest(nil, b), do: b
  defp earliest(a, nil), do: a
  defp earliest(a, b), do: min(a, b)

  defp life(life) do
    [
      life.rev,
      life.ended,
      life.retired_at,
      life.end_reason,
      life.valid_from,
      life.valid_to,
      life.replaced_by,
      life.qualifiers |> Enum.map(&Tuple.to_list/1) |> Enum.sort()
    ]
  end

  defp review(review), do: [review.rev, review.state, review.agent_changed]
end
