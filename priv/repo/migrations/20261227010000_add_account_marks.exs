defmodule Ontic.Repo.Migrations.AddAccountMarks do
  # The Work or Personal mark of an account (ontic.domains.account_marks), and which
  # account the mark of a profile follows. The key is a digest, never an email.
  use Ecto.Migration

  def change do
    create table(:account_marks, primary_key: false) do
      add :key, :text, primary_key: true
      add :domain, :text, null: false
      add :by_owner, :boolean, null: false
      add :marked_at, :utc_datetime_usec, null: false
    end

    create constraint(:account_marks, :account_marks_domain,
             check: "domain IN ('work', 'personal')"
           )

    alter table(:profile_domains) do
      add :account_key, :text
    end
  end
end
