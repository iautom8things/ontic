defmodule Ontic.Repo.Migrations.RenameOwnerTag do
  # Rewrites the owner's old tag in stored rows (Ontic.Compat.LegacyOwner).
  # The previous release reads both spellings and serves while this runs, so
  # it can still add an old one before the switch. Readers accept those.
  #
  # Each column renames one word: the old spelling of the owner's tag or of
  # the owner's end reason, and an actor id only on the owner's own changes.
  # Batches of at most 5,000 rows go in id order, each in its own short
  # transaction. Only the ledger tables refuse updates, so only their
  # batches lift the table's triggers, and only for that transaction. A
  # rerun continues where a failed run stopped and with nothing left takes no
  # lock. change_rows keeps each old row as it was written.
  use Ecto.Migration

  alias Ontic.Compat.LegacyOwner

  @disable_ddl_transaction true
  @disable_migration_lock true

  @owner_change "actor_kind IN ('owner', '#{LegacyOwner.old("owner")}')"

  # {table, column, current word, extra condition}
  @renames [
    {"changes", "actor_id", "owner", @owner_change},
    {"changes", "actor_kind", "owner", nil},
    {"turns", "by", "owner", nil},
    {"turns", "stop_reason", "ended_by_owner", nil},
    {"session_inbox", "by", "owner", nil},
    {"sessions", "end_reason", "ended_by_owner", nil},
    {"watches", "end_reason", "ended_by_owner", nil},
    {"eval_answers", "graded_by", "owner", nil},
    {"eval_runs", "failure_reason", "ended_by_owner", nil},
    {"look_versions", "who", "owner", nil},
    {"look_preset_revisions", "who", "owner", nil}
  ]
  @ledger_tables ~w(changes eval_answers eval_runs look_versions look_preset_revisions)
  @batch 5_000
  @tries 10
  @backoff_ms 200

  def up, do: rename(repo())
  def down, do: :ok

  @doc false
  def rename(repo) do
    Enum.each(@renames, &rename_column(repo, &1, <<0::128>>))
  end

  defp rename_column(repo, {table, column, current, extra} = rename, after_id) do
    where = "#{column} = $1 AND id > $2" <> if(extra, do: " AND #{extra}", else: "")

    %{rows: rows} =
      repo.query!(
        "SELECT id FROM #{table} WHERE #{where} ORDER BY id LIMIT #{@batch}",
        [LegacyOwner.old(current), after_id],
        timeout: :infinity
      )

    case List.flatten(rows) do
      [] ->
        :ok

      ids ->
        update!(repo, table, column, current, ids, @tries)
        if length(ids) == @batch, do: rename_column(repo, rename, List.last(ids))
    end
  end

  defp update!(repo, table, column, current, ids, tries) do
    ledger? = table in @ledger_tables

    repo.transaction(
      fn ->
        repo.query!("SET LOCAL lock_timeout = '2s'")
        if ledger?, do: repo.query!("ALTER TABLE #{table} DISABLE TRIGGER USER")

        repo.query!(
          "UPDATE #{table} SET #{column} = $1 WHERE id = ANY($2) AND #{column} = $3",
          [current, ids, LegacyOwner.old(current)],
          timeout: :infinity
        )

        if ledger?, do: repo.query!("ALTER TABLE #{table} ENABLE TRIGGER USER")
      end,
      timeout: :infinity
    )
  rescue
    error in Postgrex.Error ->
      if error.postgres[:code] == :lock_not_available and tries > 1 do
        # Queued writers drain before the next try.
        Process.sleep(@backoff_ms)
        update!(repo, table, column, current, ids, tries - 1)
      else
        reraise error, __STACKTRACE__
      end
  end
end
