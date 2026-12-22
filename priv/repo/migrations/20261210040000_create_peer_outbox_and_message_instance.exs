defmodule Ontic.Repo.Migrations.CreatePeerOutboxAndMessageInstance do
  # Stage AM3 (ontic.tools, ontic.runtime.session). An agent's message to an
  # agent on another of the owner's machines waits in peer_outbox until that
  # machine takes it, at most 24 hours, and its body is cleared once it is
  # delivered or expires. A message that came from another machine keeps
  # the sender's machine and name on its inbox row and on the turn it
  # started, since that session has no row here.
  use Ecto.Migration

  def change do
    for table <- [:session_inbox, :turns] do
      alter table(table) do
        add :sender_instance, :string
        add :sender_name, :string
      end
    end

    create index(:session_inbox, [:sender_instance, :message_id],
             where: "sender_instance IS NOT NULL"
           )

    create table(:peer_outbox) do
      add :status, :text, null: false, default: "queued"
      add :message_id, :text, null: false
      add :sender_session_id, :binary_id, null: false
      add :sender_agent_id, :binary_id
      add :sender_name, :text, null: false
      add :sender_domain, :text, null: false
      add :target_instance, :text, null: false
      add :target_ref, :text, null: false
      add :target_session_id, :binary_id
      add :target_name, :text
      add :via, :text, null: false
      add :body, :text
      add :attempts, :integer, null: false, default: 0
      add :next_attempt_at, :utc_datetime_usec
      add :expires_at, :utc_datetime_usec, null: false
      add :delivered_at, :utc_datetime_usec
      add :last_error, :text
      timestamps()
    end

    create constraint(:peer_outbox, :peer_outbox_status,
             check: "status IN ('queued', 'delivered', 'expired', 'failed')"
           )

    create constraint(:peer_outbox, :peer_outbox_sender_domain,
             check: "sender_domain IN ('work', 'personal')"
           )

    create unique_index(:peer_outbox, [:target_instance, :message_id])
    create index(:peer_outbox, [:target_instance, :status, :next_attempt_at])
    create index(:peer_outbox, [:sender_session_id, :inserted_at])
  end
end
