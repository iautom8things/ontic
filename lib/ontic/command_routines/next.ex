defmodule Ontic.CommandRoutines.Next do
  @moduledoc """
  What the Keeper of a run does next (ontic.command_routines.req.ends). It is pure:
  the run's row and one look at its files and process in, one action out. So every
  way a run can go has a row in a table test, and none of them waits for ever.
  """
  alias Ontic.CommandRoutines.{Exec, Run}

  @type look :: %{
          file: Exec.file(),
          process: Exec.process(),
          now: DateTime.t(),
          draining?: boolean(),
          boot_id: String.t() | nil,
          launches: 0..3,
          since_launch_ms: non_neg_integer() | nil,
          launch_error: String.t() | nil,
          missing: 0..3,
          since_stop_ms: non_neg_integer() | nil
        }

  @typedoc "How a try ended. `retry?` is false when no further try may follow."
  @type ending :: %{
          outcome: String.t(),
          exit_code: integer() | nil,
          reason: String.t() | nil,
          finished_at: DateTime.t(),
          retry?: boolean()
        }

  @type action ::
          :wait
          | :launch
          | {:follow, pid :: pos_integer()}
          | :ask_stop
          | :kill
          | :give_up
          | {:end, ending()}

  @doc "The next action for `run`."
  @spec next(Run.t(), look()) :: action()
  def next(%Run{}, _look), do: :wait
end
