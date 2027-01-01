defmodule Ontic.Repo.Migrations.LetBillingPlansEnd do
  # A plan with closed months ends and keeps them (ontic.billing.ended).
  use Ecto.Migration

  def change do
    alter table(:billing_plans) do
      add :last_month, :date
    end
  end
end
