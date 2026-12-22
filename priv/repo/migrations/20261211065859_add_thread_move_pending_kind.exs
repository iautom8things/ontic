defmodule Ontic.Repo.Migrations.AddThreadMovePendingKind do
  use Ecto.Migration

  # A plain thread's ask to move into a project (Ontic.Threads.Move).
  @kinds ~w(report conflict proposal digest hold quota_turn agent_changed handover_step grade_run unguarded_session protocol_drift message_loop)

  def up do
    replace_kind_check(@kinds ++ ["thread_move"])
  end

  def down do
    # Older versions cannot decode this kind. Keep its text and settlement history.
    execute "ALTER TABLE pending_items DISABLE TRIGGER USER"
    execute "UPDATE pending_items SET kind = 'protocol_drift' WHERE kind = 'thread_move'"
    execute "ALTER TABLE pending_items ENABLE TRIGGER USER"
    replace_kind_check(@kinds)
  end

  defp replace_kind_check(kinds) do
    values = Enum.map_join(kinds, ", ", &"'#{&1}'")
    drop constraint(:pending_items, :pending_items_kind)
    create constraint(:pending_items, :pending_items_kind, check: "kind IN (#{values})")
  end
end
