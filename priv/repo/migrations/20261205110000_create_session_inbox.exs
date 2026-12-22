defmodule Ontic.Repo.Migrations.CreateSessionInbox do
  # Stage C1 (ontic.runtime.session). Two records beside sessions and turns,
  # outside the ledger like them.
  #
  # session_inbox holds the messages a session has yet to send its harness:
  # the owner's queued messages and system messages (hold decisions, Recovery's
  # continue line, the missed-question task). A row goes out once, at the
  # next turn boundary, in insert order, and its text is cleared when it
  # goes, so the table never keeps a copy of the conversation.
  #
  # turn_tools names the tools in flight in a session's running turn, as the
  # last events showed them, for the handoff after a crash, hang or restart.
  # Tool names only, never a call's input or output.
  use Ecto.Migration

  import Ontic.Compat.LegacyOwner, only: [old: 1]

  def change do
    create table(:session_inbox) do
      add :session_id, references(:sessions), null: false
      add :message_id, :text, null: false
      add :by, :text, null: false
      add :text, :text
      add :delivered_at, :utc_datetime_usec
      timestamps()
    end

    create unique_index(:session_inbox, [:session_id, :message_id])
    create index(:session_inbox, [:session_id, :inserted_at])

    create constraint(:session_inbox, :session_inbox_by,
             check: "by IN ('#{old("owner")}', 'agent', 'system')"
           )

    create table(:turn_tools) do
      add :session_id, references(:sessions), null: false
      add :turn_seq, :integer, null: false
      add :tools, {:array, :text}, null: false, default: []
      timestamps()
    end

    create unique_index(:turn_tools, [:session_id])
  end
end
