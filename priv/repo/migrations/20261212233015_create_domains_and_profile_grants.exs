defmodule Ontic.Repo.Migrations.CreateDomainsAndProfileGrants do
  use Ecto.Migration

  alias Ontic.Ledger.Migration

  @scrub_pending """
  UPDATE session_inbox i SET text = NULL,
    delivered_at = now() AT TIME ZONE 'UTC', updated_at = now() AT TIME ZONE 'UTC',
    attachments = '{"skipped":"domain_revoked"}'::jsonb
  FROM sessions s
  WHERE i.session_id = s.id AND i.delivered_at IS NULL AND i.by = 'peer'
    AND ontic_personal_watch(i.via, i.message_id, i.attachments)
  """

  def change do
    create table(:domains, primary_key: false) do
      add :id, :uuid, primary_key: true
      add :slug, :text, null: false
      add :name, :text, null: false
    end

    create unique_index(:domains, [:slug])

    create constraint(:domains, :rollback_domains,
             check: "slug IN ('work', 'personal') AND id = md5('ontic.domain.' || slug)::uuid"
           )

    Migration.audit_table(:domains)
    Migration.refuse_updates(:domains)

    create table(:profile_grants) do
      add :profile_domain_id, references(:profile_domains), null: false
      add :domain_id, references(:domains), null: false
      add :active, :boolean, null: false, default: true
    end

    create unique_index(:profile_grants, [:profile_domain_id, :domain_id])
    Migration.audit_table(:profile_grants)

    # N-1 stores the source and stable message ID without the domain stamp.
    # Only a known Work watch can exempt an unstamped notification.
    execute(
      """
      CREATE FUNCTION ontic_personal_watch(source text, msg text, metadata jsonb)
      RETURNS boolean LANGUAGE sql STABLE AS $$
        SELECT CASE
          WHEN metadata->>'watch_domain' = 'personal' THEN true
          WHEN metadata->>'watch_domain' = 'work' THEN false
          WHEN source = 'watches' THEN NOT EXISTS (
            SELECT 1 FROM watches WHERE domain = 'work'
              AND id::text = substring(msg FROM '^watch-(.{36})-')
          )
          WHEN source = 'pr.watch' THEN NOT EXISTS (
            SELECT 1 FROM pr_watches WHERE domain = 'work'
              AND id::text = substring(msg FROM '^pr-watch-(.{36})-')
          )
          ELSE false
        END
      $$
      """,
      "DROP FUNCTION IF EXISTS ontic_personal_watch(text, text, jsonb)"
    )

    # let_any_login_hear_personal_wakes takes this trigger and its two functions away for good,
    # so the way back drops them only when they are there.
    # Serialize watch inserts with remaps. If the remap wins, even an older
    # writer that already checked the profile cannot queue the private text.
    execute(
      """
      CREATE FUNCTION ontic_guard_watch_inbox() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF ontic_personal_watch(NEW.via, NEW.message_id, NEW.attachments) THEN
          PERFORM 1 FROM profile_domains m JOIN sessions s
            ON m.harness = s.harness AND m.profile = s.profile
            WHERE s.id = NEW.session_id AND m.domain = 'personal'
            FOR SHARE OF m;
          IF NOT FOUND THEN RETURN NULL; END IF;
        END IF;
        RETURN NEW;
      END
      $$
      """,
      "DROP FUNCTION IF EXISTS ontic_guard_watch_inbox()"
    )

    execute(
      """
      CREATE TRIGGER ontic_guard_watch_inbox BEFORE INSERT ON session_inbox
      FOR EACH ROW WHEN (NEW.by = 'peer' AND NEW.delivered_at IS NULL
        AND (NEW.via IN ('watches', 'pr.watch') OR NEW.attachments ? 'watch_domain'))
      EXECUTE FUNCTION ontic_guard_watch_inbox()
      """,
      "DROP TRIGGER IF EXISTS ontic_guard_watch_inbox ON session_inbox"
    )

    # Install the trigger before copying existing mappings. Its table lock
    # excludes a concurrent remap until the backfill commits.
    execute(
      """
      CREATE FUNCTION ontic_sync_profile_grants() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF TG_OP = 'UPDATE' AND OLD.domain = 'personal' AND NEW.domain = 'work' THEN
          #{@scrub_pending}
            AND s.harness = OLD.harness AND s.profile = OLD.profile;
        END IF;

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
      """,
      "DROP FUNCTION ontic_sync_profile_grants()"
    )

    execute(
      """
      CREATE TRIGGER ontic_sync_profile_grants AFTER INSERT OR UPDATE OF domain ON profile_domains
      FOR EACH ROW EXECUTE FUNCTION ontic_sync_profile_grants()
      """,
      "DROP TRIGGER ontic_sync_profile_grants ON profile_domains"
    )

    # The ledger keeps this migration's history even when the tables roll back.
    execute(
      """
      DO $$
      DECLARE
        change_id uuid := gen_random_uuid();
        previous text := current_setting('ontic.change_id', true);
      BEGIN
        INSERT INTO changes (id, actor_kind, actor_id, reason, at)
        VALUES (change_id, 'system', 'migrations', 'Backfilled domains and profile grants',
                clock_timestamp() AT TIME ZONE 'UTC');
        PERFORM set_config('ontic.change_id', change_id::text, true);

        INSERT INTO domains (id, slug, name)
        SELECT md5('ontic.domain.' || slug)::uuid, slug, initcap(slug)
        FROM (VALUES ('work'), ('personal')) AS seed(slug);

        INSERT INTO profile_grants (id, profile_domain_id, domain_id)
        SELECT gen_random_uuid(), m.id, d.id FROM profile_domains m JOIN domains d
        ON d.slug = 'work' OR m.domain = 'personal';

        -- No remap fires for a profile already on Work or absent at upgrade.
        #{@scrub_pending}
          AND NOT EXISTS (
            SELECT 1 FROM profile_domains m
            WHERE m.harness = s.harness AND m.profile = s.profile AND m.domain = 'personal'
          );

        PERFORM set_config('ontic.change_id', coalesce(previous, ''), true);
      END
      $$
      """,
      "SELECT 1"
    )
  end
end
