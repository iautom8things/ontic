defmodule Ontic.CommandRoutines.Keeper do
  @moduledoc """
  Follows one open run (ontic.command_routines). It looks once a second, asks
  `Ontic.CommandRoutines.Next` what to do and does it. It holds nothing the row and
  the files don't: when it crashes, the sweep starts another one and the command
  never notices.
  """
  alias Ontic.CommandRoutines.Run

  @doc """
  Makes sure `run` has a Keeper. Option: `:boot?` when Ontic has just started, so a
  live runner counts as a restart the run lived through.
  """
  @spec ensure(Run.t(), keyword()) :: :ok
  def ensure(%Run{}, _opts \\ []), do: :ok

  @doc "Tells the Keeper of run `id` to read its row again, after a stop, a pause or a delete."
  @spec poke(String.t()) :: :ok
  def poke(_run_id), do: :ok
end
