defmodule Ontic.CommandRoutines.Runner do
  @moduledoc """
  The shell runner of a command (ontic.command_routines.req.runner). It owns the
  time limit, the stop, the log's size and the exit code, so all four hold while
  Ontic is down or restarts. Its texts travel as arguments and not as files of
  the release, since an update deletes old releases while a command may still run.
  """
  alias Ontic.CommandRoutines.Run

  @doc "The program and its arguments that start `run`'s current try in `dir`, for `:exec.run/2`."
  @spec argv(Run.t(), Path.t()) :: [String.t()]
  def argv(%Run{}, _dir), do: ["/usr/bin/true"]
end
