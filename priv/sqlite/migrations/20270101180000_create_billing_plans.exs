defmodule Ontic.Repo.Sqlite.Migrations.CreateBillingPlans do
  # The twin of the Postgres migration with this version (ontic.billing.rows).
  use Ecto.Migration

  def up do
    execute("""
    CREATE TABLE "billing_plans" (
      "id" TEXT NOT NULL,
      "name" TEXT NOT NULL,
      "billing" TEXT NOT NULL,
      "domain" TEXT NOT NULL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "billing_plans_pkey" PRIMARY KEY (id)
    )
    """)

    execute("""
    CREATE TABLE "billing_plan_prices" (
      "id" TEXT NOT NULL,
      "plan_id" TEXT NOT NULL,
      "from_month" TEXT NOT NULL,
      "usd" REAL NOT NULL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "billing_plan_prices_pkey" PRIMARY KEY (id),
      CONSTRAINT "billing_plan_prices_plan_id_fkey" FOREIGN KEY (plan_id) REFERENCES billing_plans(id) ON DELETE CASCADE
    )
    """)

    execute("""
    CREATE TABLE "billing_plan_logins" (
      "id" TEXT NOT NULL,
      "plan_id" TEXT NOT NULL,
      "harness" TEXT NOT NULL,
      "account_key" TEXT,
      "profile" TEXT,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "billing_plan_logins_pkey" PRIMARY KEY (id),
      CONSTRAINT "billing_plan_logins_plan_id_fkey" FOREIGN KEY (plan_id) REFERENCES billing_plans(id) ON DELETE CASCADE
    )
    """)

    execute("""
    CREATE TABLE "billing_periods" (
      "id" TEXT NOT NULL,
      "plan_id" TEXT NOT NULL,
      "month" TEXT NOT NULL,
      "entered_usd" REAL,
      "closed_at" TEXT,
      "fee_usd" REAL,
      "extra_usd" REAL,
      "outside_usd" REAL,
      "list_usd" REAL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "billing_periods_pkey" PRIMARY KEY (id),
      CONSTRAINT "billing_periods_plan_id_fkey" FOREIGN KEY (plan_id) REFERENCES billing_plans(id) ON DELETE CASCADE
    )
    """)

    execute("""
    CREATE TABLE "usage_readings" (
      "id" TEXT NOT NULL,
      "harness" TEXT NOT NULL,
      "account_key" TEXT,
      "profile" TEXT NOT NULL,
      "read_at" TEXT NOT NULL,
      "extra_usd" REAL,
      "week_percent" REAL,
      "inserted_at" TEXT NOT NULL,
      "updated_at" TEXT NOT NULL,
      CONSTRAINT "usage_readings_pkey" PRIMARY KEY (id)
    )
    """)

    execute(
      "CREATE UNIQUE INDEX billing_plan_prices_plan_id_from_month_index ON billing_plan_prices (plan_id, from_month)"
    )

    execute("""
    CREATE UNIQUE INDEX billing_plan_logins_harness_account_key_index ON billing_plan_logins (harness, account_key)
      WHERE (account_key IS NOT NULL)
    """)

    execute("""
    CREATE UNIQUE INDEX billing_plan_logins_harness_profile_index ON billing_plan_logins (harness, profile)
      WHERE (account_key IS NULL)
    """)

    execute("CREATE INDEX billing_plan_logins_plan_id_index ON billing_plan_logins (plan_id)")

    execute(
      "CREATE UNIQUE INDEX billing_periods_plan_id_month_index ON billing_periods (plan_id, month)"
    )

    execute("CREATE INDEX usage_readings_read_at_index ON usage_readings (read_at)")
  end

  def down do
    for table <-
          ~w(usage_readings billing_periods billing_plan_logins billing_plan_prices billing_plans),
        do: execute("DROP TABLE #{table}")
  end
end
