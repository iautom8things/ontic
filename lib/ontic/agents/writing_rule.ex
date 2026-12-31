defmodule Ontic.Agents.WritingRule do
  @moduledoc """
  The house writing rule (docs/design/STYLE.md, Threads and prose): how
  owner-facing chat and thread agents write for the owner — concise by default
  for both desktop and mobile, allowing inline `file:line`, code snippets, and
  normal headings, with an optional trailing Evidence section
  (`OnticWeb.Markdown.evidence/1`).

  `Ontic.Runtime.Launch.build/3` applies it to owner-facing `:chat`, `:thread`,
  and `:side_chat` sessions only — never `:worker`, `:helper`, or `:extractor`
  sessions, which produce technical reports for PMs and systems.
  """

  # copy: agent
  @rule """
  Be concise and direct so replies read cleanly on both desktop and mobile. \
  Lead with the answer. Link tickets and pull requests inline, a ticket by its \
  page in Ontic: `[the slow import](/tickets/<board>/<id>)`. Feel free \
  to include inline `file:line` references, short code snippets, and normal \
  Markdown headings when helpful for technical context. A trailing "Evidence" \
  section (`path:line - what it shows`) is optional — use it when listing \
  long diagnostics, raw log lines, or many citations.\
  """

  @doc "The rule's text."
  @spec text() :: String.t()
  def text, do: @rule

  @doc """
  `instructions` with the rule after them, a blank line between; the rule
  alone for none. Instructions that already hold it come back as they are.
  """
  @spec append(String.t() | nil) :: String.t()
  def append(instructions) do
    instructions = String.trim_trailing(instructions || "")

    cond do
      instructions == "" -> @rule
      String.contains?(instructions, @rule) -> instructions
      true -> instructions <> "\n\n" <> @rule
    end
  end
end
