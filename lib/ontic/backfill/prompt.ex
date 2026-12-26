defmodule Ontic.Backfill.Prompt do
  @moduledoc """
  What a chunk job tells its extractor session. A prompt names the chunk,
  the kinds and approved link kinds to use and how to propose a candidate.
  An archive prompt points at `archive.read_chunk`, so the archive's text
  reaches the extractor through the archive tools, not the prompt. A source prompt
  carries the items its job fetched, each with the id the extractor cites.

  No prompt carries an eval question (ontic.visibility.eval_questions_hidden):
  nothing here reads them.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Backfill.Chunk
  alias Ontic.Ontology.{Kind, LinkKind}
  alias Ontic.Repo

  @starter_definitions %{
    "person" =>
      "a human being. Never a bot, an agent, a session or pane, a tool, a command, a product or a feature.",
    "agent" => "software that acts on its own, such as Project PM or a worker. Never a human.",
    "conversation" =>
      "one chat or agent session, including a terminal pane named like app-4c or app-tests.",
    "artifact" =>
      "a document, tool, slash command, product or feature, such as /review or a release checklist.",
    "project" => "a body of work with a goal, such as Website redesign.",
    "decision" => "a choice someone made.",
    "meeting" => "a call or meeting at a time.",
    "slack_channel" => "a Slack channel.",
    "slack_thread" => "a thread of Slack replies.",
    "note" => "a short written note.",
    "ticket" => "a bw or Jira ticket.",
    "repo" => "a code repository.",
    "pull_request" =>
      "a pull request, named by repository and number, such as acme/app#12. A number alone is read as this project's repository, so name the repository when the text is about another one.",
    "domain" => "work or personal."
  }

  @definitions Map.merge(@starter_definitions, Ontic.Compat.HostDefaults.prompt_examples())

  @doc "The prompt for an archive chunk."
  @spec archive(Chunk.t()) :: String.t()
  def archive(%Chunk{source: :archive} = chunk) do
    """
    Archive chunk #{chunk.n}: #{chunk.record_count} records of #{archive_label(chunk)}, about #{chunk.token_count} tokens.

    Read it with archive.read_chunk, chunk #{chunk.n}. Each page ends with a next_cursor; call it again with that cursor until next_cursor is null, so you read every record once.

    #{rules()}
    Cite each candidate's record with from: the record's uuid as read_chunk shows it.
    """
  end

  @doc "The prompt for one page of a source chunk's items, each `%{id:, at:, text:}`."
  @spec source(Chunk.t(), [map()], pos_integer(), pos_integer()) :: String.t()
  def source(%Chunk{} = chunk, items, page, pages) do
    """
    #{label(chunk)}, page #{page} of #{pages}. Each item starts with its id in brackets and the time it was written. A thread reply also names the id of the message that started its thread, which may sit on another page or in an earlier read.

    #{Enum.map_join(items, "\n\n", &"[#{&1.id}] #{&1.at || "time unknown"}#{thread(&1)}\n#{&1.text}")}

    #{rules()}
    Cite each candidate's item with from: the item's id, the text in brackets.
    """
  end

  defp thread(item) do
    case Map.get(item, :locator) do
      %{"thread_ts" => parent} when is_binary(parent) and parent != item.id ->
        ", a reply in the thread of [#{parent}]"

      _top_level ->
        ""
    end
  end

  defp archive_label(%Chunk{project_id: id}) do
    case Repo.get(Ontic.Projects.Project, id) do
      nil -> "the project's archive"
      project -> Ontic.Backfill.archive_label(project)
    end
  end

  defp label(%Chunk{source: :slack, target: target}), do: "Slack messages from #{target}"
  defp label(%Chunk{source: :jira, target: target}), do: "Jira issues from the filter #{target}"
  defp label(%Chunk{source: :bw, target: target}), do: "bw tickets on the board #{target}"
  defp label(%Chunk{source: :artifacts, target: target}), do: "Files under #{target}"

  defp rules do
    definitions = if Ontic.Instances.starter?(), do: @starter_definitions, else: @definitions

    kinds =
      Repo.all(
        from k in Kind, where: k.status == :approved, order_by: k.key, select: {k.key, k.label}
      )

    link_kinds =
      Repo.all(
        from k in LinkKind,
          where: k.status == :approved,
          order_by: k.key,
          select: {k.key, k.object, k.cardinality}
      )

    """
    For every fact you find, call candidates.propose once: the subject's name and kind, the predicate, and the value (for a predicate that links to a node, the other node's name, with object_kind). Write facts as the text states them for every other predicate; do not guess. When the text says when something became true, pass valid_from. When two wordings in this text mean the same value, pass the others in equivalent_to. You never write facts yourself: the backfill merge commits candidates later.

    Before proposing a value for a single-valued predicate (one), call candidates.standing for that subject and predicate. When your wording means the same state as a standing or proposed value, propose it with that value in equivalent_to.
    For a decision, also propose who decided (decided_by, a person), why (because, the reason as a value) and the earlier decision it replaces (supersedes, a decision), each only when the text states it. Leave out what the text does not state. Never guess: writing a message about a decision does not make its author the one who decided, and a later decision on the same topic does not by itself replace an earlier one.
    When the message a fact comes from carries a marker that an agent sent it for a person, such as "Sent using Claude", pass sent_by_agent true. It is information only: propose the same facts as you would without it.
    A status is a short state, such as live, idle or blocked on review. Put dates, counts, coverage, who can use it and causes in separate note facts on the same subject, each citing its item.

    Kinds:
    #{Enum.map_join(kinds, "\n", fn {key, label} -> "- #{key}: #{Map.get(definitions, key, label)}" end)}
    An @ followed by an id, such as @U0123ABCD, is a Slack account. Name a person only when the text gives the name.
    Predicates: #{Enum.map_join(link_kinds, ", ", fn {key, object, cardinality} -> "#{key} (#{object}, #{cardinality})" end)}.
    """
  end
end
