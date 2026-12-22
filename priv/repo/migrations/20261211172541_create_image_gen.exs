defmodule Ontic.Repo.Migrations.CreateImageGen do
  # IMAGE_GEN1 (ontic.tools.image_gen_setting). Where media.generate_image
  # runs: one setting per host, a singleton row keyed by true like
  # house_model, audited, so each change is one ledger change by the owner.
  # With no row the setting reads Auto. Additive: rolling back drops it.
  use Ecto.Migration

  alias Ontic.Ledger.Migration, as: LedgerMigration

  def change do
    create table(:image_gen, primary_key: false) do
      add :id, :boolean, primary_key: true, default: true
      add :mode, :text, null: false
      add :harness, :text
      add :profile, :text
      add :model, :text
      timestamps()
    end

    create constraint(:image_gen, :image_gen_singleton, check: "id")
    create constraint(:image_gen, :image_gen_mode, check: "mode IN ('auto', 'custom', 'off')")

    create constraint(:image_gen, :image_gen_harness,
             check: "harness IS NULL OR harness IN ('codex', 'grok', 'antigravity')"
           )

    create constraint(:image_gen, :image_gen_custom_names_profile,
             check: "mode <> 'custom' OR (harness IS NOT NULL AND profile IS NOT NULL)"
           )

    LedgerMigration.audit_table(:image_gen)
  end
end
