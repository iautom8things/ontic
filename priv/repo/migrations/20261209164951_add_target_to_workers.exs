defmodule Ontic.Repo.Migrations.AddTargetToWorkers do
  # Nothing reads or writes this column since worker targets went away, and
  # every row reads local by its default. It stays so that a build from before
  # still starts after Go back. Drop it, with its check, one release after the
  # first release without targets (.spec/decisions/postgres.md).
  use Ecto.Migration

  def change do
    alter table(:workers) do
      add :target, :text, null: false, default: "local"
    end

    create constraint(:workers, :workers_target_check, check: "target IN ('local', 'devbox')")
  end
end
