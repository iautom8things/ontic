defmodule Ontic.Repo.Sqlite.Migrations.CreateDomainCrossings do
  # The twin of the Postgres migration with this version.
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "domain_crossings" (
      "thread" TEXT NOT NULL,
      "asked_at" TEXT NOT NULL,
      "agreed_at" TEXT,
      CONSTRAINT "domain_crossings_pkey" PRIMARY KEY (thread)
    )
    """)
  end

  def down, do: execute("DROP TABLE domain_crossings")
end
