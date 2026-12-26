defmodule Ontic.Repo.Migrations.AddPermissionToWorkers do
  # The owner's Run free pick on one worker (ontic.web.threads.req.permission_toggle).
  # Null while they picked none and the Worker template decides.
  use Ecto.Migration

  def change do
    alter table(:workers) do
      add :permission, :text
    end
  end
end
