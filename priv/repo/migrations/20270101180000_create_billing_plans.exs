defmodule Ontic.Repo.Migrations.CreateBillingPlans do
  @moduledoc """
  What the owner pays for the logins, by the month (ontic.billing.rows). The words in billing and
  domain have no check, since SQLite can't widen one later. No trigger of the ledger is on these
  tables.
  """
  use Ecto.Migration

  def change do
    create table(:billing_plans) do
      add :name, :text, null: false
      add :billing, :text, null: false
      add :domain, :text, null: false
      timestamps()
    end

    create table(:billing_plan_prices) do
      add :plan_id, references(:billing_plans, on_delete: :delete_all), null: false
      add :from_month, :date, null: false
      add :usd, :float, null: false
      timestamps()
    end

    create table(:billing_plan_logins) do
      add :plan_id, references(:billing_plans, on_delete: :delete_all), null: false
      add :harness, :text, null: false
      add :account_key, :text
      add :profile, :text
      timestamps()
    end

    create table(:billing_periods) do
      add :plan_id, references(:billing_plans, on_delete: :delete_all), null: false
      add :month, :date, null: false
      add :entered_usd, :float
      add :closed_at, :utc_datetime_usec
      add :fee_usd, :float
      add :extra_usd, :float
      add :outside_usd, :float
      add :list_usd, :float
      timestamps()
    end

    create table(:usage_readings) do
      add :harness, :text, null: false
      add :account_key, :text
      add :profile, :text, null: false
      add :read_at, :utc_datetime_usec, null: false
      add :extra_usd, :float
      add :week_percent, :float
      timestamps()
    end

    create unique_index(:billing_plan_prices, [:plan_id, :from_month])

    create unique_index(:billing_plan_logins, [:harness, :account_key],
             where: "account_key IS NOT NULL"
           )

    create unique_index(:billing_plan_logins, [:harness, :profile], where: "account_key IS NULL")
    create index(:billing_plan_logins, [:plan_id])
    create unique_index(:billing_periods, [:plan_id, :month])
    create index(:usage_readings, [:read_at])
  end
end
