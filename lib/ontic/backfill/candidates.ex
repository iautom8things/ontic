defmodule Ontic.Backfill.Candidates do
  @moduledoc """
  An extractor's writes (ontic.backfill.extractors_write_candidates). An
  extractor session proposes candidates for the chunk it was started for,
  and only that chunk: the session's id names the chunk, so a session can
  neither write into another chunk nor write anything but candidates.

  Each candidate cites one item of its chunk (a record uuid of an archive
  chunk, or the id of a message, issue, ticket or file a source job gave
  the extractor), from which it takes its source kind, locator and
  observed_at. A candidate needs a world time, so one citing an item with
  no time of its own is refused unless it passes valid_from: the merge
  could not place an undated value among dated ones. Its text passes secret-scan before the ledger opens its
  transaction (ontic.visibility.agent_text_screened): a candidate drawn from
  the triage-chief archive is refused on a finding or a failed screen and
  writes no row and no change, while one from any other source is stored
  with each found span as [redacted] and flagged.

  A refused archive candidate is broadcast on the chunk's topic, so the
  chunk's job can count it for the digest without writing a row for it.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.{Ledger, Ontology, Repo}
  alias Ontic.Backfill.{Candidate, Chunk, Records}
  alias Ontic.Ontology.{LinkKind, Node, Numbered}
  alias Ontic.Projects.Project

  @fields [:subject, :subject_kind, :predicate, :value, :object_kind, :equivalents, :excerpt]
  @standing_limit 20

  @doc "The topic a chunk's refusals go to while its job runs."
  @spec topic(String.t()) :: String.t()
  def topic(chunk_id), do: "backfill:chunk:" <> chunk_id

  @doc "The running chunk an extractor session was started for, or nil."
  @spec chunk_for_session(String.t()) :: Chunk.t() | nil
  def chunk_for_session(session_id) do
    Repo.one(
      from c in Chunk,
        where: c.session_id == ^session_id and c.status == :running,
        limit: 1
    )
  end

  @doc "Reads standing facts and the run's pending values, including for a subject with no node yet."
  @spec standing(Chunk.t(), String.t(), String.t(), String.t()) :: %{
          standing: [%{value: String.t(), valid_from: String.t()}],
          proposed: [%{value: String.t()}]
        }
  def standing(%Chunk{} = chunk, subject, subject_kind, predicate) do
    name_key = Node.normalize(subject)
    kind_key = normalize_kind(subject_kind)

    if Repo.exists?(from k in LinkKind, where: k.key == ^predicate) do
      pending = pending_values(chunk.run_id, name_key, kind_key, predicate)
      standing_slot(chunk, name_key, kind_key, predicate, pending)
    else
      %{standing: [], proposed: []}
    end
  end

  defp standing_slot(chunk, name_key, kind_key, predicate, pending) do
    domain = Repo.get!(Project, chunk.project_id).domain
    scope = [as: {:agent, domain}]

    name = Numbered.name(kind_key, name_key, chunk.project_id)
    node = Ontology.node_named(kind_key, name, domain: domain)

    with %Node{id: id} <- node,
         {:ok, %Node{}} <- Ontology.get(id, scope) do
      standing =
        id
        |> Ontology.facts_for(scope)
        |> Enum.filter(
          &(&1.subject_id == id and &1.predicate == predicate and
              &1.status in [:current, :conflict])
        )
        |> Enum.sort_by(& &1.valid_from, {:desc, DateTime})
        |> Enum.map(&%{value: fact_value(&1), valid_from: DateTime.to_iso8601(&1.valid_from)})

      proposed = proposed_values(pending, standing)
      %{standing: Enum.take(standing, @standing_limit), proposed: proposed}
    else
      nil -> %{standing: [], proposed: proposed_values(pending, [])}
      _ -> %{standing: [], proposed: []}
    end
  end

  defp pending_values(run_id, name_key, kind_key, predicate) do
    from(c in Candidate,
      where: c.run_id == ^run_id and c.predicate == ^predicate and c.status == :pending,
      order_by: [desc: c.inserted_at],
      select: {c.subject, c.subject_kind, c.value}
    )
    |> Repo.all()
    |> Enum.filter(fn {subject, kind, _value} ->
      Node.normalize(subject) == name_key and normalize_kind(kind) == kind_key
    end)
    |> Stream.map(fn {_subject, _kind, value} -> {Node.normalize(value), value} end)
  end

  defp proposed_values(pending, standing) do
    standing_keys = MapSet.new(standing, &Node.normalize(&1.value))

    pending
    |> Stream.reject(fn {key, _value} -> MapSet.member?(standing_keys, key) end)
    |> Stream.uniq_by(&elem(&1, 0))
    |> Enum.take(@standing_limit)
    |> Enum.map(fn {_key, value} -> %{value: value} end)
  end

  defp fact_value(%{object_node: %Node{name: name}}), do: name
  defp fact_value(fact), do: fact.value_text

  defp normalize_kind(kind), do: kind |> String.trim() |> String.downcase()

  @doc """
  Writes one candidate as `actor` for `chunk`. `attrs` takes subject,
  subject_kind, predicate, value, object_kind, from (the item id), valid_from,
  equivalents, excerpt and sent_by_agent. Returns `{:ok, candidate}` or `{:error, reason}`,
  where an archive candidate the screen refused answers
  `{:error, {:archive_text_refused, fields, why}}`.
  """
  @spec propose(Ledger.actor(), Chunk.t(), map()) :: {:ok, Candidate.t()} | {:error, term()}
  def propose(actor, %Chunk{} = chunk, attrs) do
    with {:ok, item} <- item(chunk, attrs[:from]),
         :ok <- dated(item, attrs[:valid_from]) do
      archive? = chunk.source == :archive

      texts =
        for field <- @fields,
            Map.has_key?(attrs, field),
            into: %{},
            do: {field, {Candidate, field, attrs[field]}}

      actor
      |> Ledger.transact(
        "Proposed a fact candidate from #{chunk.source} chunk #{chunk.n}",
        fn change ->
          t = change.texts

          {:ok,
           Repo.insert!(%Candidate{
             run_id: chunk.run_id,
             project_id: chunk.project_id,
             chunk_id: chunk.id,
             attempt: chunk.attempts,
             source_kind: Chunk.source_kind(chunk),
             locator: locator(chunk, item),
             observed_at: time(item["at"]),
             author_account_id: item["author_account_id"],
             subject: t[:subject],
             subject_kind: t[:subject_kind],
             predicate: t[:predicate],
             value: t[:value],
             object_kind: t[:object_kind],
             valid_from: Records.usec(attrs[:valid_from]),
             equivalents: t[:equivalents] || [],
             excerpt: excerpt(t[:excerpt]),
             archive: archive?,
             redacted: change.redacted_fields != [],
             sent_by_agent: attrs[:sent_by_agent] == true
           })}
        end,
        texts: texts,
        archive: archive?
      )
      |> case do
        {:ok, {_change, candidate}} ->
          {:ok, candidate}

        {:error, {:archive_text_refused, _fields, _why}} = error ->
          Phoenix.PubSub.broadcast(Ontic.PubSub, topic(chunk.id), {:candidate_refused, chunk.id})
          error

        error ->
          error
      end
    end
  end

  @doc "The live candidates of a chunk: those its last attempt wrote, oldest first."
  @spec live(Chunk.t()) :: [Candidate.t()]
  def live(%Chunk{id: id, attempts: attempt}) do
    Repo.all(
      from c in Candidate,
        where: c.chunk_id == ^id and c.attempt == ^attempt,
        order_by: [asc: c.inserted_at]
    )
  end

  defp item(chunk, from) when is_binary(from) do
    case Chunk.item(chunk, from) do
      nil -> {:error, "#{from} is not a record or item of chunk #{chunk.n}. Cite one you read."}
      item -> {:ok, item}
    end
  end

  defp item(_chunk, _from),
    do: {:error, "from is required: the record uuid or item id the fact comes from."}

  defp dated(item, valid_from) do
    if valid_from || time(item["at"]),
      do: :ok,
      else:
        {:error,
         "#{item["id"]} has no time of its own. Pass valid_from when the text says when it became true; otherwise leave the fact out."}
  end

  defp locator(%Chunk{source: :archive} = chunk, item),
    do: %{"archive_id" => chunk.archive_id, "uuid" => item["id"]}

  defp locator(_chunk, item), do: item["locator"] || %{"id" => item["id"]}

  defp excerpt(nil), do: nil
  defp excerpt(text), do: String.slice(text, 0, 280)

  defp time(at), do: Records.parse_time(at)
end
