defmodule Ontic.Repo.Migrations.AddProfileSettings do
  use Ecto.Migration

  def up do
    execute "ALTER TABLE profile_domains ALTER COLUMN domain DROP NOT NULL"

    alter table(:profile_domains) do
      add :disabled, :boolean, default: false, null: false
      add :note, :text
    end
  end

  def down do
    alter table(:profile_domains) do
      remove :disabled
      remove :note
    end

    # Even an unmapped profile gets a Work grant. Both tables refuse deletes
    # outside this transaction, which holds their locks until commit.
    execute "ALTER TABLE profile_grants DISABLE TRIGGER ontic_require_change"

    execute """
    DELETE FROM profile_grants USING profile_domains
    WHERE profile_grants.profile_domain_id = profile_domains.id AND profile_domains.domain IS NULL
    """

    execute "ALTER TABLE profile_grants ENABLE TRIGGER ontic_require_change"
    execute "ALTER TABLE profile_domains DISABLE TRIGGER ontic_require_change"
    execute "DELETE FROM profile_domains WHERE domain IS NULL"
    execute "ALTER TABLE profile_domains ENABLE TRIGGER ontic_require_change"
    execute "ALTER TABLE profile_domains ALTER COLUMN domain SET NOT NULL"
  end
end
