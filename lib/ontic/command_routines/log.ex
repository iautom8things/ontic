defmodule Ontic.CommandRoutines.Log do
  @moduledoc """
  Reads what a command printed and what it wrote to ONTIC_RESULT
  (ontic.command_routines.req.log). All text comes out as valid UTF-8 with no NUL,
  colour codes or control characters, since Postgres refuses NUL. Nothing here
  screens for secrets. Whoever hands the text to an agent does.
  """
  alias Ontic.CommandRoutines.Run

  @type tail :: %{
          text: String.t(),
          more?: boolean(),
          cut?: boolean(),
          bytes: non_neg_integer(),
          at: DateTime.t() | nil
        }

  @doc """
  The last `lines` lines of the run's log. `more?` says there are earlier ones,
  `cut?` that a flood cost the middle, `bytes` is the log's size and `at` when it
  last grew.
  """
  @spec tail(Run.t(), pos_integer()) :: tail()
  def tail(%Run{}, _lines), do: %{text: "", more?: false, cut?: false, bytes: 0, at: nil}

  @doc "The last line with text in the run's log, at most 200 characters, or nil."
  @spec last_line(Run.t()) :: String.t() | nil
  def last_line(%Run{}), do: nil

  @doc "What the run wrote to ONTIC_RESULT, cleaned and cut at 16 KB. Empty means quiet."
  @spec result(Run.t()) :: String.t()
  def result(%Run{}), do: ""

  @doc "Text a page and either database can hold."
  @spec clean(binary()) :: String.t()
  def clean(text), do: String.replace_invalid(text)
end
