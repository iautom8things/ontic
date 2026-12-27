defmodule Ontic.Repo.Migrations.AddStarterToThreads do
  # Who started a thread and from where, and when the owner last wrote in it
  # (ontic.runtime.session.req.thread_starter). An older release leaves these out, so a
  # thread it makes counts as the owner's. The migration after this one fills old rows.
  use Ecto.Migration

  def change do
    alter table(:threads) do
      add :started_by, :text, null: false, default: "owner"
      add :parent_thread_id, :uuid
      add :opener, :text
      add :starter_name, :text
      add :owner_last_wrote_at, :utc_datetime_usec
    end

    create index(:sessions, [:ended_at],
             where: "kind = 'helper' AND status = 'ended'",
             name: :sessions_helper_ended_at_idx
           )
  end
end
