defmodule Ontic.Jobs.BillingRead do
  @moduledoc """
  Keeps what each login says of its extra use, and closes the months that are over
  (ontic.billing.readings, ontic.billing.closing). Oban's cron asks five minutes before each
  hour, so the last reading of a month is one of its last minutes. A machine that was off then
  closes the month within the hour after its next start.
  """
  use Oban.Worker, queue: :default, max_attempts: 1

  alias Ontic.{Billing, Logins}

  @impl Oban.Worker
  def timeout(_job), do: to_timeout(minute: 3)

  @impl Oban.Worker
  def perform(_job) do
    Billing.record(Logins.windows())
    Billing.close_due()
  end
end
