defmodule Ontic.Repo.Migrations.EnforceSingleOwner do
  # Hardens the single-owner invariant at the database layer
  # (ontic.access.req.single_owner): refuses migration if more than one user
  # row exists, then installs a constant unique index allowing at most one row
  # in users across every connection and race.
  use Ecto.Migration

  def up do
    execute """
    DO $$
    BEGIN
      IF (SELECT count(*) FROM users) > 1 THEN
        RAISE EXCEPTION 'Cannot enforce single owner: users table holds more than one row';
      END IF;
    END $$;
    """

    execute "CREATE UNIQUE INDEX users_single_owner_index ON users ((true))"
  end

  def down do
    execute "DROP INDEX users_single_owner_index"
  end
end
