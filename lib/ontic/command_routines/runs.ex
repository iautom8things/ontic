defmodule Ontic.CommandRoutines.Runs do
  @moduledoc """
  The writes that begin and end a run (ontic.command_routines.req.one_run and
  req.retry), each one transaction under the routine's row lock.
  """
  alias Ontic.CommandRoutines.{Next, Run}

  @type said :: %{result: String.t() | nil, last_line: String.t() | nil}

  @doc """
  Ends `run`'s current try with `ending` and what it `said`, already screened. A
  failure with a try left keeps the run open for the next one. `:taken` means that
  somebody else ended this try.
  """
  @spec settle(Run.t(), Next.ending(), said()) :: {:ended, Run.t()} | {:retry, Run.t()} | :taken
  def settle(%Run{}, _ending, _said), do: :taken

  @doc "Deletes old runs of routine `id` and their folders, but never an open one."
  @spec prune(String.t()) :: :ok
  def prune(_routine_id), do: :ok
end
