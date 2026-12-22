defmodule Ontic.Repo.Migrations.AddAttachmentsToSessionInbox do
  use Ecto.Migration

  def change do
    alter table(:session_inbox) do
      add :attachments, :map, null: false, default: %{}
    end
  end
end
