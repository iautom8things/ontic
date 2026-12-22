defmodule Ontic.Jobs.AttentionRefresh do
  @moduledoc """
  Checks home's bw and Slack sources every five minutes. Home also checks
  them on entry. Both paths read only while a page is connected and the
  last successful check is more than a minute old.
  """
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 60]

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    Ontic.Attention.refresh_stale(DateTime.utc_now())
  end
end
