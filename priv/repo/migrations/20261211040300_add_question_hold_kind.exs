defmodule Ontic.Repo.Migrations.AddQuestionHoldKind do
  # Stage POLISH1 (ontic.web.threads.req.question_card). An agent's question
  # (Claude's AskUserQuestion, Codex's requestUserInput) waits as a question
  # hold until the owner answers or dismisses it. A kind of its own keeps the
  # paths that read an ask as "allow this call" from answering it empty.
  use Ecto.Migration

  @old "kind IN ('draft', 'tool', 'ask', 'field_change', 'cross_domain')"
  @new "kind IN ('draft', 'tool', 'ask', 'field_change', 'cross_domain', 'question')"

  def up do
    drop constraint(:holds, :holds_kind)
    create constraint(:holds, :holds_kind, check: @new)
  end

  def down do
    drop constraint(:holds, :holds_kind)
    create constraint(:holds, :holds_kind, check: @old)
  end
end
