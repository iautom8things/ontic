defmodule Ontic.Repo.Migrations.CreateSetupClaims do
  # Short-lived, single-use owner claim digests for fresh local installs
  # (ontic.access.req.loopback_owner_claim). Holds only the SHA-256 digest of
  # the claim code, never the raw code. Not ledger-audited (auth bootstrap
  # state, like users and users_tokens).
  use Ecto.Migration

  def change do
    create table(:setup_claims) do
      add :token_digest, :binary, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :consumed_at, :utc_datetime_usec
      add :attempts, :integer, null: false, default: 0
      add :max_attempts, :integer, null: false, default: 5
      add :last_attempt_at, :utc_datetime_usec

      timestamps()
    end

    create unique_index(:setup_claims, [:token_digest])
    create index(:setup_claims, [:consumed_at, :expires_at])

    create constraint(:setup_claims, :setup_claims_attempts_non_negative, check: "attempts >= 0")

    create constraint(:setup_claims, :setup_claims_max_attempts_positive,
             check: "max_attempts >= 1"
           )

    create constraint(:setup_claims, :setup_claims_expiry_after_insert,
             check: "expires_at > inserted_at"
           )
  end
end
