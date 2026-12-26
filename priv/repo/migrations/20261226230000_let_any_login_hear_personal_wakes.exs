defmodule Ontic.Repo.Migrations.LetAnyLoginHearPersonalWakes do
  @moduledoc """
  The owner runs a personal project on any login (ontic.domains.req.owner_any_login),
  so a watch or a wake of that project reaches its session there. Until now the
  database dropped such a message on a login not marked Personal, and emptied the
  waiting ones when a login was marked Work. An older release runs without both.
  """
  use Ecto.Migration

  def up do
    execute "DROP TRIGGER ontic_guard_watch_inbox ON session_inbox"
    execute "DROP FUNCTION ontic_guard_watch_inbox()"

    execute """
    CREATE OR REPLACE FUNCTION ontic_sync_profile_grants() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      UPDATE profile_grants SET active = false
      WHERE profile_domain_id = NEW.id AND active AND NEW.domain = 'work'
        AND domain_id = (SELECT id FROM domains WHERE slug = 'personal');

      INSERT INTO profile_grants (id, profile_domain_id, domain_id)
      SELECT gen_random_uuid(), NEW.id, id FROM domains
      WHERE slug = 'work' OR NEW.domain = 'personal'
      ON CONFLICT (profile_domain_id, domain_id) DO UPDATE
      SET active = true WHERE NOT profile_grants.active;
      RETURN NEW;
    END
    $$
    """

    execute "DROP FUNCTION ontic_personal_watch(text, text, jsonb)"
  end

  # The older release runs beside this schema, so nothing comes back.
  def down, do: :ok
end
