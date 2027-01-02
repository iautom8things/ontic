defmodule Ontic.Memory.StartList do
  @moduledoc """
  The short list of sentences an agent reads when it starts
  (ontic.runtime.session.req.start_list), at most 2,000 tokens.

  What the owner said or confirmed comes first, then standing decisions of any
  age, then rules and traps, then the newest notes. A decision leaves only when
  it is replaced or taken back. A line too long for what is left is skipped, and
  a shorter one after it still goes in. What is read live has no line: tickets,
  pull requests, files and conversations.

  `config :ontic, Ontic.Memory, start_list: :in_order` turns it on. Without it
  an agent gets the older list, sorted by date (`Ontic.Context.Snapshot`).
  `Ontic.Memory.Compare` prints both.
  """
  alias Ontic.{Memory, Repo}
  alias Ontic.Ontology.Resolver

  @tokens 2_000
  # No list this long fits, so nothing past it is worded.
  @worded 200
  @live ~w(ticket pull_request artifact conversation meeting slack_channel slack_thread)
  # What says who decided, why and what it replaced belongs to its decision.
  @record ~w(decided_by decided_in because supersedes belongs_to made_by made_in)

  @titles [
    decisions: "## Decisions",
    rules: "## Rules and traps",
    notes: "## Newest notes"
  ]

  @doc "Whether agents start with this list."
  @spec on?() :: boolean()
  def on?, do: Ontic.Env.get(Memory, [])[:start_list] == :in_order

  @doc "Whether a predicate only records who decided or made something, why, or where it belongs."
  @spec record?(String.t()) :: boolean()
  def record?(predicate), do: predicate in @record

  @doc "The tokens the list may take."
  def tokens, do: @tokens

  @doc """
  Picks from `rows` (`Ontic.Context.Snapshot.line_rows/1`, authorized and
  standing) what fits, in order. Each kept row gets its `:tier` and its
  `:text`. Answers `{kept, how many could have come}`. `scope` is the reader's.
  """
  @spec pick([map()], term(), keyword()) :: {[map()], non_neg_integer()}
  def pick(rows, scope, opts \\ []) do
    replaced = replaced(rows)

    candidates =
      rows
      |> Enum.reject(fn row ->
        row.predicate in @record or row.subject_id in replaced or
          (row.kind in @live and not reviewed?(row)) or Resolver.quiet?(row.fact) or
          (row.kind == "project" and row.predicate == "status" and row.value_text == "active")
      end)
      |> one_per_decision()
      |> Enum.map(&Map.merge(&1, %{tier: tier(&1), at: &1.valid_from || &1.inserted_at}))
      |> Enum.sort_by(&{order(&1.tier), sentence_first(&1), -DateTime.to_unix(&1.at), &1.ref})

    {worded(candidates, scope, opts) |> fit(opts[:tokens] || @tokens), length(candidates)}
  end

  @doc "The list as lines of the brief, its sections in order."
  @spec render([map()], non_neg_integer()) :: [String.t()]
  def render(kept, left_out) do
    sections =
      for {tier, title} <- [{:owner, "## What #{Ontic.Identity.display_name()} said"} | @titles],
          rows = Enum.filter(kept, &(&1.tier == tier)),
          rows != [],
          line <- ["", title | Enum.map(rows, & &1.text)],
          do: line

    more = if left_out > 0, do: "#{left_out} more did not fit. ", else: ""

    if kept == [] and left_out == 0,
      do: [],
      else: sections ++ ["", more <> "Ask with `recall`. Cite a line as its [[f-...]]."]
  end

  # A decision another one supersedes has been replaced, whatever its own row says.
  defp replaced(rows) do
    for({id, _names} <- Resolver.replacements(for r <- rows, do: {r.fact, r.subject}), do: id)
    |> MapSet.new()
  end

  # One line for a decision: what was agreed, else what was noted of it.
  defp one_per_decision(rows) do
    {decisions, others} = Enum.split_with(rows, &(&1.kind == "decision"))

    chosen =
      for {_id, group} <- Enum.group_by(decisions, & &1.subject_id) do
        Enum.min_by(
          group,
          &{rank(&1.predicate), not owners?(&1), -DateTime.to_unix(&1.inserted_at), &1.ref}
        )
      end

    chosen ++ others
  end

  defp rank("agreement"), do: 0
  defp rank("note"), do: 1
  defp rank(_predicate), do: 2

  defp tier(row) do
    cond do
      owners?(row) -> :owner
      row.kind == "decision" -> :decisions
      Memory.type(row.fact) in ["rule", "trap"] -> :rules
      true -> :notes
    end
  end

  defp order(tier), do: Enum.find_index([:owner, :decisions, :rules, :notes], &(&1 == tier))

  # In what the owner said, decisions, rules and traps come before a confirmed
  # fact. Among decisions, one kept on purpose comes before a collected one.
  defp sentence_first(row), do: if(Memory.type(row.fact) == "fact", do: 1, else: 0)

  # Their review and the ledger say what is the owner's, never the fact's own text.
  defp owners?(row), do: reviewed?(row) or row.by_owner?

  defp reviewed?(row), do: row.review in [:confirmed, :corrected]

  defp worded(candidates, scope, opts) do
    candidates = Enum.take(candidates, @worded)
    facts = candidates |> Enum.map(& &1.fact) |> Repo.preload([:subject, :object_node])

    for {row, line} <- Enum.zip(candidates, Memory.lines(facts, scope)) do
      project = opts[:projects] && opts[:projects][row.project_id]
      Map.put(row, :text, "- " <> Memory.brief(line, project))
    end
  end

  defp fit(rows, tokens) do
    {kept, _left} =
      Enum.reduce(rows, {[], tokens}, fn row, {kept, left} ->
        cost = Ontic.Context.Snapshot.tokens(row.text)
        if cost > left, do: {kept, left}, else: {[row | kept], left - cost}
      end)

    Enum.reverse(kept)
  end
end
