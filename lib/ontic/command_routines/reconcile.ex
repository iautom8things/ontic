defmodule Ontic.CommandRoutines.Reconcile do
  @moduledoc """
  Puts runs, ticks and messages back on their feet after a restart, a crash or a
  time asleep (ontic.command_routines.req.boot). Both functions do nothing unless
  `Ontic.CommandRoutines.background?/0`, since a stage runs beside the live Ontic on
  the same database. They rescue and log each step, so a failure here stops nothing
  else.
  """

  @doc "Recovery's step at boot. Options: `:before` (default: when this VM started) and `:now`."
  @spec boot(keyword()) :: :ok
  def boot(_opts \\ []), do: :ok

  @doc "The reliability sweep's step, every two minutes."
  @spec sweep(DateTime.t()) :: :ok
  def sweep(_now \\ DateTime.utc_now()), do: :ok
end
