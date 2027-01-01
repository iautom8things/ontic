defmodule Ontic.Repo.Sqlite.Migrations.CreateCopyDomains do
  # The twin of the Postgres migration with this version (ontic.platform.copy_outside_conversations).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "copy_domains" (
      "place" TEXT NOT NULL,
      "domain" TEXT NOT NULL CONSTRAINT copy_domains_domain_limit CHECK (length(domain) <= 255),
      "at" TEXT NOT NULL,
      CONSTRAINT "copy_domains_pkey" PRIMARY KEY (place)
    )
    """)
  end

  def down, do: execute("DROP TABLE copy_domains")
end
