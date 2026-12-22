defmodule Ontic.Repo.Migrations.SearchIndexes do
  # The palette's text indexes (ontic.web.shell.req.palette_streaming).
  # Threads and workers had none, so every keystroke read both tables
  # whole. Each index is on an expression, not a generated column: the
  # ledger snapshots audited rows whole and Undo writes them back, which a
  # generated column refuses. Ontic.Search writes the same expressions
  # character for character so Postgres picks these indexes.
  use Ecto.Migration

  @thread_text "lower(coalesce(title, '') || ' ' || coalesce(worktree_branch, ''))"
  @thread_words "to_tsvector('simple', coalesce(title, '') || ' ' || coalesce(worktree_branch, ''))"

  @worker_text "lower(coalesce(title, '') || ' ' || coalesce(ticket_ref, '') || ' ' || coalesce(substring(rtrim(worktree, '/') from '[^/]*$'), ''))"
  @worker_words "to_tsvector('simple', coalesce(title, '') || ' ' || coalesce(ticket_ref, ''))"

  def change do
    execute(
      "CREATE INDEX threads_search_trgm ON threads USING gin ((#{@thread_text}) gin_trgm_ops)",
      "DROP INDEX threads_search_trgm"
    )

    execute(
      "CREATE INDEX threads_search_words ON threads USING gin ((#{@thread_words}))",
      "DROP INDEX threads_search_words"
    )

    execute(
      "CREATE INDEX workers_search_trgm ON workers USING gin ((#{@worker_text}) gin_trgm_ops)",
      "DROP INDEX workers_search_trgm"
    )

    execute(
      "CREATE INDEX workers_search_words ON workers USING gin ((#{@worker_words}))",
      "DROP INDEX workers_search_words"
    )

    create index(:sessions, ["lower(ticket_ref)"],
             name: :sessions_ticket_ref_index,
             where: "ticket_ref IS NOT NULL"
           )
  end
end
