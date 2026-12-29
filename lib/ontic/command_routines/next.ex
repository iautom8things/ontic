defmodule Ontic.CommandRoutines.Next do
  @moduledoc """
  What the Keeper of a run does next (ontic.command_routines.req.ends). It is pure:
  the run's row and one look at its files and process in, one action out. So every
  way a run can go has a row in a table test, and none of them waits for ever.

  In a look, `launches`, `launch_error` and the two `since_` times are what this
  Keeper did itself, so a new one starts from none. `missing` counts the looks in
  a row, this one included, that found the runner gone.
  """
  alias Ontic.CommandRoutines.{Exec, Limits, Run}

  # A runner needs its 30 seconds of grace and a little more.
  @stop_ms 60_000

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
  def next(%Run{pid: pid} = run, look) do
    case look.file do
      {:ended, how, code, at} -> {:end, ended(how, code, run, %{look | now: at})}
      {:running, runner} -> taken(run, look, runner, "It disappeared without an exit code.")
      :none when is_integer(pid) -> taken(run, look, pid, "Ontic lost this run's files.")
      :dropped -> {:end, unstarted(run, look)}
      _none_or_new -> not_taken(run, look)
    end
  end

  @doc """
  Whether a run, or its next try, waited over two hours for its start. A slot from
  the weekend does not start on Monday.
  """
  @spec too_late?(Run.t(), DateTime.t()) :: boolean()
  def too_late?(%Run{} = run, now) do
    due = run.retry_at || run.scheduled_for || run.inserted_at
    DateTime.diff(now, due) > Limits.too_late_seconds()
  end

  ## A runner has it

  defp taken(run, %{process: :alive}, runner, _lost) when run.pid != runner, do: {:follow, runner}

  defp taken(%Run{stop_requested_at: nil}, %{process: :alive}, _runner, _lost), do: :wait

  defp taken(_run, %{process: :alive, since_stop_ms: ms}, _runner, _lost)
       when is_integer(ms) and ms >= @stop_ms,
       do: :kill

  defp taken(_run, %{process: :alive}, _runner, _lost), do: :ask_stop
  defp taken(_run, %{process: :unknown}, _runner, _lost), do: :wait

  defp taken(run, look, _runner, lost) do
    if look.missing < Limits.missing_looks(), do: :wait, else: {:end, lost(run, look, lost)}
  end

  ## No runner has it yet

  defp not_taken(run, look) do
    cond do
      waiting?(run, look.now) -> :wait
      run.stop_requested_at != nil -> give_up(run, look)
      look.draining? -> :wait
      too_late?(run, look.now) -> give_up(run, look)
      just_launched?(look) -> :wait
      look.launches < Limits.launch_tries() -> :launch
      true -> give_up(run, look)
    end
  end

  defp waiting?(%Run{retry_at: %DateTime{} = at, stop_requested_at: nil}, now),
    do: DateTime.after?(at, now)

  defp waiting?(_run, _now), do: false

  # A launch that was refused before it made a folder left nothing to wait for, and
  # whoever presses Test with a wrong folder should not wait half a minute.
  defp just_launched?(%{file: :none, launch_error: why}) when is_binary(why), do: false

  defp just_launched?(%{since_launch_ms: ms}),
    do: is_integer(ms) and ms < Limits.launch_wait_ms()

  # Without a folder there is no file to take back from a slow runner.
  defp give_up(run, %{file: :none} = look), do: {:end, unstarted(run, look)}
  defp give_up(_run, _look), do: :give_up

  ## Endings

  defp unstarted(run, look) do
    cond do
      run.stop_requested_at != nil ->
        stopped(run, look)

      not too_late?(run, look.now) ->
        failed(run, look, look.launch_error || "It did not start.")

      run.attempt == 1 ->
        ending(run, look, "missed", "It could not start within two hours.")

      true ->
        %{failed(run, look, "Its next try came too late.") | retry?: false}
    end
  end

  defp ended(:stopped, _code, run, look), do: stopped(run, look)

  defp ended(:limit, _code, run, look),
    do: ending(run, look, "timed_out", "Stopped at its limit of #{limit(run)}.")

  defp ended(:exit, 0, run, look), do: %{ending(run, look, "ok", nil) | exit_code: 0}

  # On its way down the machine ends each program, and many answer with a plain 1.
  defp ended(:exit, code, run, look) do
    ending =
      if restarted?(run, look),
        do: interrupted(run, look),
        else: failed(run, look, exit_reason(code))

    %{ending | exit_code: code}
  end

  defp lost(run, look, reason) do
    cond do
      run.stop_requested_at != nil -> stopped(run, look)
      restarted?(run, look) -> interrupted(run, look)
      true -> failed(run, look, reason)
    end
  end

  # A launch on a machine that names no boot saves an empty text.
  defp restarted?(%Run{boot_id: saved}, %{boot_id: now}),
    do: saved not in [nil, ""] and now not in [nil, ""] and saved != now

  defp interrupted(run, look),
    do: ending(run, look, "interrupted", "This machine restarted while it ran.")

  defp failed(run, look, reason), do: %{ending(run, look, "failed", reason) | retry?: true}

  # Whoever asks for a stop leaves its reason on the row, where an agent has a name.
  defp stopped(%Run{stopped_by: by, reason: reason} = run, look) do
    words =
      if by in [nil, "owner"], do: "Stopped by the owner.", else: reason || "Stopped by #{by}."

    ending(run, look, "stopped", words)
  end

  defp ending(run, look, outcome, reason) do
    %{
      outcome: outcome,
      exit_code: nil,
      reason: reason,
      finished_at: finished_at(run, look.now),
      retry?: false
    }
  end

  # The runner's clock has seconds, so a short run can seem to end before it began.
  defp finished_at(%Run{started_at: started_at}, at) do
    {microsecond, _precision} = at.microsecond
    at = %{at | microsecond: {microsecond, 6}}
    if started_at, do: Enum.max([at, started_at], DateTime), else: at
  end

  defp exit_reason(126), do: "Its folder or a program could not be used (exit code 126)."
  defp exit_reason(127), do: "A program was not found (exit code 127)."

  defp exit_reason(137),
    do: "Something killed it (exit code 137). The machine may have run out of memory."

  defp exit_reason(143), do: "Something ended it from outside (exit code 143)."
  defp exit_reason(code) when code > 128, do: "Ended by signal #{code - 128} (exit code #{code})."
  defp exit_reason(code), do: "Exit code #{code}."

  defp limit(%Run{time_limit_minutes: minutes}) do
    case {div(minutes, 60), rem(minutes, 60)} do
      {0, minutes} -> "#{minutes} min"
      {hours, 0} -> "#{hours} h"
      {hours, minutes} -> "#{hours} h #{minutes} min"
    end
  end
end
