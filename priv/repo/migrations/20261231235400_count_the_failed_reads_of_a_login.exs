defmodule Ontic.Repo.Migrations.CountTheFailedReadsOfALogin do
  @moduledoc """
  How many reads of a login failed in a row, and when the first of them did
  (ontic.events.failing_login). A machine that sleeps reads nothing, so its night adds none.
  """
  use Ecto.Migration

  def change do
    alter table(:event_sources) do
      add :failed_reads, :integer, null: false, default: 0
      add :failing_since, :utc_datetime_usec
    end
  end
end
