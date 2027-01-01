# What the work cost the owner

The usage table says what each piece of work is worth at API prices. This subject says what it cost the owner, who mostly pays a fee for each month and now and then for extra use. It covers the tables that hold the plans and the sum of a month. No page shows it yet, and the owner cannot enter a plan yet.

Two lines are never crossed. No piece of work costs more than its API price on a plan with a fee, so a plan that is hardly used shows as unused and not as expensive work. And what is not known is called not known: a percentage of a limit never becomes dollars.

```spec-meta
id: ontic.billing
kind: module
status: draft
summary: "Ontic.Billing.month/2 gives each plan's calendar month (UTC): its fee, extra use, what the counted use cost, the unused part and the part from outside Ontic. Ontic.Billing.cost/2 turns an entry into the owner's dollars. Ontic.Jobs.BillingRead keeps what the logins say each hour and closes the months that are over. Ontic.Billing.Month is the sum alone."
surface:
  - lib/ontic/billing.ex
  - lib/ontic/billing/month.ex
  - lib/ontic/billing/plan.ex
  - lib/ontic/billing/price.ex
  - lib/ontic/billing/login.ex
  - lib/ontic/billing/period.ex
  - lib/ontic/billing/reading.ex
  - lib/ontic/jobs/billing_read.ex
decisions:
  - ontic.decision.test_tiers
```

```spec-requirements
- id: ontic.billing.rows
  priority: must
  statement: "`billing_plans` holds what the owner pays for: a plan with a fee (`flat`) or a key billed by the token (`metered`), and whose money it is, work or personal. `billing_plan_prices` holds its fee from a month on, and `billing_plan_logins` the logins it pays for, by account, or by profile for use that names no account. A login has one plan. `billing_periods` holds a plan's month: what the owner entered and, once closed, its numbers. `usage_readings` holds what a login said of its extra use in dollars and of its week. No trigger of the ledger is on them."
- id: ontic.billing.month
  priority: must
  statement: "The pool of a flat plan is its fee and the extra use that falls on counted use, which is the extra use without the part from outside Ontic, and never more than the counted use at API prices. While the month runs the fee counts by the time that is over. Counted use costs its API price times one rate, the pool divided by the API price of all counted use, and never more than 1. The rest of the pool is unused, the rest of the extra use is outside Ontic, and with the cost they add up to the fee and the extra use. An amount the owner entered is the whole month and replaces both, with no split by the day. Metered use costs its API price, or the amount entered, with no limit to the rate. A plan whose fee or extra use is not known has no rate and no cost."
- id: ontic.billing.outside
  priority: must
  statement: "A login's extra use is its last reading of the month. A rise between two readings is outside Ontic when no turn of that login ran in the time between them, give or take the quarter of an hour a charge can come late. When a login of a plan was used and did not say its extra use in dollars, the plan's extra use is not known."
- id: ontic.billing.readings
  priority: must
  statement: "Each hour `Ontic.Jobs.BillingRead` keeps what the logins here say, each account once, with the newest reading this machine or a linked one has of it (`Ontic.Logins.windows/1`), and only when it is newer than the last one kept. A linked machine sends readings only within the domains of its link. Extra use in dollars is what Claude says it cost this month. Extra use that is off, never bought or at none is 0. Codex counts credits, whose price it does not say, so once some are used its dollars are not known. Antigravity and Grok do not say it."
- id: ontic.billing.closing
  priority: must
  statement: "The same hourly run closes each month that is over and that a plan counts in, from the plan's first price on, after it kept the readings. It runs five minutes before the hour, so a month's last reading is one of its last minutes. A machine that was off closes the month after its next start."
- id: ontic.billing.ended
  priority: must
  statement: "A plan that has a closed month or an entered amount is never deleted: taken away, it ends with the running month and its months stay. Another one is deleted. An ended plan pays for no use after its last month."
- id: ontic.billing.final
  priority: must
  statement: "Closing a month that is over keeps each plan's fee, extra use and counted use for good, so its rate stays when use is counted later or a price changes. A month that runs cannot be closed. An amount the owner enters afterwards still counts, over the kept numbers."
- id: ontic.billing.cost
  priority: must
  statement: "An entry belongs to the plan of its account, and one that names no account to the plan of its profile. Its cost is its API price times the plan's rate. Without a plan, a rate or a known price the cost is unknown, never zero. Use with no plan is summed apart at API prices."
```

```spec-verification
- kind: tagged_tests
  covers:
    - ontic.billing.rows
    - ontic.billing.month
    - ontic.billing.outside
    - ontic.billing.readings
    - ontic.billing.closing
    - ontic.billing.ended
    - ontic.billing.final
    - ontic.billing.cost
```
