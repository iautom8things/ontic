defmodule Ontic.Repo.Sqlite.Migrations.CreateCopyReceipts do
  # The twin of the Postgres migration with this version (ontic.platform.copy_receipts).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "copy_receipts" (
      "keeper" TEXT NOT NULL CONSTRAINT copy_receipts_keeper_limit CHECK (length(keeper) <= 255),
      "kind" TEXT NOT NULL CONSTRAINT copy_receipts_kind_limit CHECK (length(kind) <= 255),
      "key" TEXT NOT NULL CONSTRAINT copy_receipts_key_limit CHECK (length(key) <= 255),
      "version" TEXT NOT NULL CONSTRAINT copy_receipts_version_limit CHECK (length(version) <= 255),
      "sha256" TEXT NOT NULL CONSTRAINT copy_receipts_sha256_limit CHECK (length(sha256) <= 255),
      "at" TEXT NOT NULL,
      CONSTRAINT "copy_receipts_pkey" PRIMARY KEY (keeper, kind, key)
    )
    """)

    execute("""
    CREATE TABLE "kept_copies" (
      "machine" TEXT NOT NULL CONSTRAINT kept_copies_machine_limit CHECK (length(machine) <= 255),
      "kind" TEXT NOT NULL CONSTRAINT kept_copies_kind_limit CHECK (length(kind) <= 255),
      "key" TEXT NOT NULL CONSTRAINT kept_copies_key_limit CHECK (length(key) <= 255),
      "domain" TEXT NOT NULL CONSTRAINT kept_copies_domain_limit CHECK (length(domain) <= 255),
      "version" TEXT NOT NULL CONSTRAINT kept_copies_version_limit CHECK (length(version) <= 255),
      "sha256" TEXT NOT NULL CONSTRAINT kept_copies_sha256_limit CHECK (length(sha256) <= 255),
      "body" TEXT NOT NULL,
      "at" TEXT NOT NULL,
      CONSTRAINT "kept_copies_pkey" PRIMARY KEY (machine, kind, key)
    )
    """)
  end

  def down do
    execute("DROP TABLE kept_copies")
    execute("DROP TABLE copy_receipts")
  end
end
