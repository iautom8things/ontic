defmodule Ontic.Backfill.CandidateTools do
  @moduledoc """
  The candidates family, the extractor's one write
  (ontic.backfill.extractors_write_candidates). `candidates.propose` writes
  a fact candidate for the calling session's chunk. `candidates.standing`
  reads the facts and proposals for a slot from that chunk's run. Both
  answer sessions without a running chunk with an error. The Backfill extractor's grant
  holds this family and the archive family only, so an extractor can write
  candidates and nothing else: no fact, source or node.
  """
  @behaviour Ontic.Tools

  import Ontic.Tools.Schema

  alias Ontic.Backfill.Candidates
  alias Ontic.Tools.Render

  @impl Ontic.Tools
  def tools do
    project = if Ontic.Instances.starter?(), do: "Website redesign", else: "Support triage"
    subject = str("The subject's name, such as #{project} or Alex Lee.")

    [
      tool(
        "candidates.propose",
        "Propose one fact you found in the chunk you were given, citing the record or item it comes from. The backfill merge commits candidates later, folding equal values and ordering them in time; you never write facts yourself.",
        %{
          "subject" => subject,
          "subject_kind" => str("The subject's kind, such as project or person."),
          "predicate" => str("An approved link kind, such as owns, status or note."),
          "value" =>
            str("The value. For a predicate that links to a node, the other node's name."),
          "object_kind" =>
            str("For a predicate that links to a node: the other node's kind, such as person."),
          "from" => str("The uuid of the record, or the id of the item, the fact comes from."),
          "valid_from" => str("When it became true, ISO 8601, when the text says."),
          "equivalent_to" =>
            strs("Other wordings from the text or candidates.standing that mean the same value."),
          "excerpt" => str("The words that support it, at most 280 characters."),
          "sent_by_agent" =>
            bool(
              "True when the message carries a marker that an agent sent it for a person, such as 'Sent using Claude'. Information only."
            )
        },
        ["subject", "subject_kind", "predicate", "value", "from"]
      ),
      tool(
        "candidates.standing",
        "Before proposing a value for a single-valued predicate such as status, read what the slot already holds: its standing facts and what other chunks of this run proposed. Reuse a wording that means the same state, or name it in equivalent_to.",
        %{
          "subject" => subject,
          "subject_kind" => str("The subject's kind, such as project or person."),
          "predicate" => str("An approved link kind, such as status.")
        },
        ["subject", "subject_kind", "predicate"]
      )
    ]
  end

  @impl Ontic.Tools
  def call("candidates.propose", args, ctx) do
    with {:ok, subject} <- required(args, "subject"),
         {:ok, subject_kind} <- required(args, "subject_kind"),
         {:ok, predicate} <- required(args, "predicate"),
         {:ok, value} <- required(args, "value"),
         {:ok, from} <- required(args, "from"),
         {:ok, valid_from} <- time(args, "valid_from"),
         chunk when not is_nil(chunk) <- Candidates.chunk_for_session(ctx.session.id) do
      attrs = %{
        subject: subject,
        subject_kind: subject_kind,
        predicate: predicate,
        value: value,
        object_kind: optional(args, "object_kind"),
        from: from,
        valid_from: valid_from,
        equivalents: strings(args, "equivalent_to") || [],
        excerpt: optional(args, "excerpt"),
        sent_by_agent: args["sent_by_agent"] == true
      }

      case Candidates.propose(ctx.actor, chunk, attrs) do
        {:ok, candidate} ->
          {:ok,
           %{
             candidate: candidate.id,
             message: "Proposed. The backfill merge commits candidates once every chunk is read."
           }}

        {:error, reason} ->
          {:error, Render.error(reason)}
      end
    else
      nil ->
        {:error,
         "This session reads no backfill chunk, so it has nothing to propose candidates for."}

      {:error, _} = error ->
        error
    end
  end

  def call("candidates.standing", args, ctx) do
    with {:ok, subject} <- required(args, "subject"),
         {:ok, subject_kind} <- required(args, "subject_kind"),
         {:ok, predicate} <- required(args, "predicate"),
         chunk when not is_nil(chunk) <- Candidates.chunk_for_session(ctx.session.id) do
      {:ok, Candidates.standing(chunk, subject, subject_kind, predicate)}
    else
      nil -> {:error, "This session reads no backfill chunk, so it has no slot to read."}
      {:error, _} = error -> error
    end
  end
end
