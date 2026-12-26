defmodule Ontic.Jobs.SharedSync do
  @moduledoc """
  Reads and writes what the owner's machines share, every five minutes: the
  ticket boards (`Ontic.Bw.AutoSync`) and which machine leads a project
  (`Ontic.Projects.LeadRecord`). One run at a time. Only the live Ontic
  does it, never a stage beside it.
  """
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: :infinity, states: [:available, :scheduled, :executing]]

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    if Ontic.CommandRoutines.background?() do
      Ontic.Projects.LeadRecord.sync()
      Ontic.Bw.AutoSync.run()
    else
      :ok
    end
  end
end
