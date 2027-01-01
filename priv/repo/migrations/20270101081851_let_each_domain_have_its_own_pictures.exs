defmodule Ontic.Repo.Migrations.LetEachDomainHaveItsOwnPictures do
  # Where pictures are made becomes a row per domain in job_models (ontic.tools.image_gen_setting).
  # The one login for both domains becomes that of its own domain, and of both for a login without
  # a mark. Off stays off for both. image_gen stays for an Ontic that goes back.
  use Ecto.Migration

  def up do
    alter table(:job_models), do: add(:off, :boolean, null: false, default: false)
    flush()

    id = Ecto.UUID.generate(version: 7)

    repo().insert_all("changes", [
      %{
        id: Ecto.UUID.dump!(id),
        actor_kind: "system",
        actor_id: "image_gen",
        reason: "the login for pictures of each domain",
        at: NaiveDateTime.utc_now()
      }
    ])

    repo().query!("SELECT set_config('ontic.change_id', $1, true)", [id])

    repo().query!("""
    INSERT INTO job_models
      (id, job, domain, harness, model, profile, off, from_before, inserted_at, updated_at)
    SELECT gen_random_uuid(), 'pictures', d.domain, i.harness,
      CASE WHEN i.mode = 'custom' THEN 'default' END, i.profile, i.mode = 'off', i.mode = 'custom',
      i.updated_at, i.updated_at
    FROM image_gen i
    CROSS JOIN (VALUES ('work'), ('personal')) AS d(domain)
    LEFT JOIN profile_domains p ON p.harness = i.harness AND p.profile = i.profile
    WHERE i.mode = 'off'
      OR (i.mode = 'custom' AND (p.domain IS NULL OR p.domain = d.domain))
    """)

    repo().query!("SELECT set_config('ontic.change_id', '', true)")
  end

  def down do
    alter table(:job_models), do: remove(:off)
  end
end
