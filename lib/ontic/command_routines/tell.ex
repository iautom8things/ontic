defmodule Ontic.CommandRoutines.Tell do
  @moduledoc """
  Who hears what about a run (ontic.command_routines.req.told_once). A run sends one
  message at most, to one reader: new text, the start of a failure or its end.
  """
  alias Ontic.CommandRoutines.{Routine, Run}

  @type changes :: %{run: map(), routine: map()}

  @doc """
  The changes for the row of an ended run and its routine at `now`: the streak, the
  digest and `tell`. Pure, and nil stands for the test of an unsaved draft.
  """
  @spec decide(Routine.t() | nil, Run.t(), DateTime.t()) :: changes()
  def decide(_routine, %Run{}, _now), do: %{run: %{}, routine: %{}}

  @doc "The message about `run`. Option: `:tail`, the screened end of its log."
  @spec text(Routine.t(), Run.t(), keyword()) :: String.t()
  def text(%Routine{}, %Run{}, _opts \\ []), do: ""

  @doc "What an agent would get for a test's `run`, or nil when it would hear nothing."
  @spec preview(Routine.t(), Run.t()) :: String.t() | nil
  def preview(%Routine{}, %Run{}), do: nil
end
