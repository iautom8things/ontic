defmodule Ontic.CommandRoutines.Limits do
  @moduledoc """
  Every number of command routines (ontic.command_routines), one function each.
  The runner takes its numbers as arguments, so a test can pass small ones.
  """

  @time_limit_minutes 240
  @time_limit_range 1..1440
  @retries 0
  @retries_range 0..3
  @retry_minutes 5
  @retry_minutes_range 1..60
  @name_characters 120
  @script_bytes 64 * 1024
  @environment_bytes 16 * 1024
  @stop_grace_seconds 30
  @log_bytes 10 * 1024 * 1024
  @log_kept_bytes 1024 * 1024
  @result_bytes 16 * 1024
  @tail_lines 40
  @tail_bytes 8 * 1024
  @tell_again_days 6
  @failure_gap_hours 24
  @missed_in_a_row 3
  @too_late_seconds 2 * 3600
  @pending_hours 24
  @keep_runs 50
  @keep_failures 20
  @launch_tries 3
  @launch_wait_ms 10_000
  @look_ms 1_000
  @missing_looks 3
  @missing_wait_ms 5_000

  @doc "The default time limit of a try, counted while the Mac is awake."
  @spec time_limit_minutes() :: pos_integer()
  def time_limit_minutes, do: @time_limit_minutes

  @doc "The time limits a routine may pick, in minutes."
  @spec time_limit_range() :: Range.t()
  def time_limit_range, do: @time_limit_range

  @doc "How often a failed run is tried again by default."
  @spec retries() :: non_neg_integer()
  def retries, do: @retries

  @doc "The numbers of tries again a routine may pick."
  @spec retries_range() :: Range.t()
  def retries_range, do: @retries_range

  @doc "The default wait before the next try."
  @spec retry_minutes() :: pos_integer()
  def retry_minutes, do: @retry_minutes

  @doc "The waits before the next try a routine may pick."
  @spec retry_minutes_range() :: Range.t()
  def retry_minutes_range, do: @retry_minutes_range

  @doc "The longest name."
  @spec name_characters() :: pos_integer()
  def name_characters, do: @name_characters

  @doc "The largest script."
  @spec script_bytes() :: pos_integer()
  def script_bytes, do: @script_bytes

  @doc "The largest environment text."
  @spec environment_bytes() :: pos_integer()
  def environment_bytes, do: @environment_bytes

  @doc "How long a stopped command may clean up before KILL."
  @spec stop_grace_seconds() :: pos_integer()
  def stop_grace_seconds, do: @stop_grace_seconds

  @doc "The log is cut when it grows past this."
  @spec log_bytes() :: pos_integer()
  def log_bytes, do: @log_bytes

  @doc "What a cut keeps of the start of the log, and of its end."
  @spec log_kept_bytes() :: pos_integer()
  def log_kept_bytes, do: @log_kept_bytes

  @doc "How much of what a script wrote to ONTIC_RESULT counts."
  @spec result_bytes() :: pos_integer()
  def result_bytes, do: @result_bytes

  @doc "The log lines in a failure message."
  @spec tail_lines() :: pos_integer()
  def tail_lines, do: @tail_lines

  @doc "The most bytes those lines may have."
  @spec tail_bytes() :: pos_integer()
  def tail_bytes, do: @tail_bytes

  @doc "When the same text, or a failure that goes on, is told again."
  @spec tell_again_days() :: pos_integer()
  def tell_again_days, do: @tell_again_days

  @doc "The least time between the messages about two streaks of failures."
  @spec failure_gap_hours() :: pos_integer()
  def failure_gap_hours, do: @failure_gap_hours

  @doc "From this many scheduled runs in a row that never ran, each counts as a failure."
  @spec missed_in_a_row() :: pos_integer()
  def missed_in_a_row, do: @missed_in_a_row

  @doc "A run, or a next try, that could not start in this time does not start any more."
  @spec too_late_seconds() :: pos_integer()
  def too_late_seconds, do: @too_late_seconds

  @doc "After this the sweep stops trying to send a message."
  @spec pending_hours() :: pos_integer()
  def pending_hours, do: @pending_hours

  @doc "The newest runs a routine keeps."
  @spec keep_runs() :: pos_integer()
  def keep_runs, do: @keep_runs

  @doc "The newest runs that failed or said something a routine keeps."
  @spec keep_failures() :: pos_integer()
  def keep_failures, do: @keep_failures

  @doc "How often a run is launched before it counts as not started."
  @spec launch_tries() :: pos_integer()
  def launch_tries, do: @launch_tries

  @doc "The wait between two launches."
  @spec launch_wait_ms() :: pos_integer()
  def launch_wait_ms, do: @launch_wait_ms

  @doc "How often the Keeper looks at a run."
  @spec look_ms() :: pos_integer()
  def look_ms, do: @look_ms

  @doc "How many looks must miss the process before it counts as gone."
  @spec missing_looks() :: pos_integer()
  def missing_looks, do: @missing_looks

  @doc "The wait between those looks."
  @spec missing_wait_ms() :: pos_integer()
  def missing_wait_ms, do: @missing_wait_ms
end
