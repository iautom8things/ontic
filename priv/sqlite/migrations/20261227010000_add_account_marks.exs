defmodule Ontic.Repo.Sqlite.Migrations.AddAccountMarks do
  # The twin of the Postgres migration with this version (ontic.domains.account_marks).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "account_marks" (
      "key" TEXT NOT NULL,
      "domain" TEXT NOT NULL,
      "by_owner" BOOL NOT NULL,
      "marked_at" TEXT NOT NULL,
      CONSTRAINT "account_marks_pkey" PRIMARY KEY (key),
      CONSTRAINT "account_marks_domain" CHECK ((domain IN ('work', 'personal')))
    )
    """)

    execute(~s(ALTER TABLE "profile_domains" ADD COLUMN "account_key" TEXT))
  end

  def down do
    execute(~s(ALTER TABLE "profile_domains" DROP COLUMN "account_key"))
    execute(~s(DROP TABLE "account_marks"))
  end
end
