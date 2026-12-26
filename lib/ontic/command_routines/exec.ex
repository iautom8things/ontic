defmodule Ontic.CommandRoutines.Exec do
  @moduledoc """
  All work with the system for command routines (ontic.command_routines): the
  run's folder, its process and the signals. Nothing else starts a process or
  writes to that folder.

  The state of a try is the name of one file in its folder, `state.new`,
  `state.running.PID`, `state.exit.CODE.UNIX`, `state.stopped.CODE.UNIX`,
  `state.limit.CODE.UNIX` or `state.dropped`. A rename is atomic, so it is also the
  lock that lets one runner start. `state.new` is made once per try.

  Callers go through `impl/0`. Config `config :ontic, Ontic.CommandRoutines, exec:
  module` replaces it, and tests get one that starts nothing. No log line here ever
  holds the script, the environment or a command line.
  """
  alias Ontic.CommandRoutines.{Environment, Run}

  @type file ::
          :none
          | :new
          | :dropped
          | {:running, pos_integer()}
          | {:ended, :exit | :stopped | :limit, 0..255, DateTime.t()}
  @type process :: :alive | :gone | :unknown | :none

  @callback launch(Run.t(), [Environment.pair()]) ::
              {:ok, group_id :: pos_integer()} | {:error, String.t()}
  @callback look(Run.t()) :: %{file: file(), process: process()}
  @callback ask_stop(pid :: pos_integer()) :: :ok
  @callback kill_leftovers(Run.t()) :: :ok
  @callback drop(Run.t()) :: :dropped | :taken
  @callback boot_id() :: String.t() | nil
  @callback remove(run_id :: String.t()) :: :ok
  @callback orphans(DateTime.t()) :: [run_id :: String.t()]

  @behaviour __MODULE__

  @doc "The module that does the work here."
  @spec impl() :: module()
  def impl, do: Ontic.Env.get(Ontic.CommandRoutines, [])[:exec] || __MODULE__

  @doc "The folder of a run's try."
  @spec dir(String.t(), pos_integer()) :: Path.t()
  def dir(run_id, attempt),
    do: Path.join([Ontic.Paths.state_dir(), "command-runs", run_id, to_string(attempt)])

  @doc """
  Starts the runner for the run's current try. It makes the folder only when there
  is none, so a second call can't start the command twice. The error is a sentence
  for the owner. It refuses unless `Ontic.CommandRoutines.background?/0`.
  """
  @impl __MODULE__
  def launch(%Run{}, _env), do: {:error, "Command routines are not ready yet."}

  @doc """
  What the files of the current try say and whether its process lives. It looks at
  the process first, so a run that ends in between is not taken for lost.
  `:unknown` means the system gave no answer.
  """
  @impl __MODULE__
  def look(%Run{}), do: %{file: :none, process: :none}

  @doc "Asks the runner `pid` to stop its command."
  @impl __MODULE__
  def ask_stop(_pid), do: :ok

  @doc "Kills what is left of the run's process group, unless its number was reused."
  @impl __MODULE__
  def kill_leftovers(%Run{}), do: :ok

  @doc "Gives up on a try no runner took. `:taken` means a slow runner has it after all."
  @impl __MODULE__
  def drop(%Run{}), do: :dropped

  @doc "What tells this boot of the machine from the one before, or nil."
  @impl __MODULE__
  def boot_id, do: nil

  @doc "Deletes the folder of a run."
  @impl __MODULE__
  def remove(_run_id), do: :ok

  @doc "The runs whose folder is older than a day at `now` and has no live runner."
  @impl __MODULE__
  def orphans(_now), do: []
end
