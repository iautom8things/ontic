defmodule Ontic.Repo.Sqlite.Migrations.LetEachDomainHaveItsOwnPictures do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  alias Ontic.Ledger.Triggers

  def up do
    execute(~s(ALTER TABLE "job_models" ADD COLUMN "off" BOOL NOT NULL DEFAULT 0))

    execute("""
    INSERT INTO job_models
      (id, job, domain, harness, model, profile, "off", from_before, inserted_at, updated_at)
    SELECT #{Triggers.uuid_sql()}, 'pictures', d.domain, i.harness,
      CASE WHEN i.mode = 'custom' THEN 'default' END, i.profile, i.mode = 'off', i.mode = 'custom',
      i.updated_at, i.updated_at
    FROM image_gen i
    CROSS JOIN (SELECT 'work' AS domain UNION ALL SELECT 'personal') AS d
    LEFT JOIN profile_domains p ON p.harness = i.harness AND p.profile = i.profile
    WHERE i.mode = 'off'
      OR (i.mode = 'custom' AND (p.domain IS NULL OR p.domain = d.domain))
    """)
  end

  def down, do: execute(~s(ALTER TABLE "job_models" DROP COLUMN "off"))
end
