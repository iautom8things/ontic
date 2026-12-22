defmodule Ontic.Repo.Migrations.AddUsageAndSessionsPerfIndexes do
  use Ecto.Migration

  def change do
    create index(:turns, [:started_at, :session_id], name: :turns_started_at_session_idx)

    create index(:sessions, ["ended_at DESC"],
             name: :sessions_quota_ended_desc_idx,
             where: "end_reason = 'quota'"
           )
  end
end
