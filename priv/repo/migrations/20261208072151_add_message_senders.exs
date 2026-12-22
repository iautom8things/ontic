defmodule Ontic.Repo.Migrations.AddMessageSenders do
  use Ecto.Migration

  @kinds ~w(report conflict proposal digest hold quota_turn agent_changed handover_step grade_run unguarded_session protocol_drift)

  def up do
    for table <- [:session_inbox, :turns] do
      alter table(table) do
        add :sender_session_id, :uuid
        add :via, :string
      end
    end

    create index(:session_inbox, [:sender_session_id, :inserted_at])
    replace_kind_check(@kinds ++ ["message_loop"])
  end

  def down do
    # Older versions cannot decode this kind. Keep its text and settlement history.
    execute "ALTER TABLE pending_items DISABLE TRIGGER USER"
    execute "UPDATE pending_items SET kind = 'protocol_drift' WHERE kind = 'message_loop'"
    execute "ALTER TABLE pending_items ENABLE TRIGGER USER"
    replace_kind_check(@kinds)
    drop index(:session_inbox, [:sender_session_id, :inserted_at])

    for table <- [:session_inbox, :turns] do
      alter table(table) do
        remove :sender_session_id
        remove :via
      end
    end
  end

  defp replace_kind_check(kinds) do
    values = Enum.map_join(kinds, ", ", &"'#{&1}'")
    drop constraint(:pending_items, :pending_items_kind)
    create constraint(:pending_items, :pending_items_kind, check: "kind IN (#{values})")
  end
end
