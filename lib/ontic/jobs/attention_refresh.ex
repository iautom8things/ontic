defmodule Ontic.Jobs.AttentionRefresh do
  @moduledoc """
  Checks home's bw source every five minutes. Home also checks it on entry.
  Both paths read only while a page is connected and the last successful check is more than a minute old.
  """
  use Oban.Worker, queue: :default, max_attempts: 1, unique: [period: 60]

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    Ontic.Attention.refresh_stale(DateTime.utc_now())
  end
end
