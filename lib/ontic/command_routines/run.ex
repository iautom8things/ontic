defmodule Ontic.CommandRoutines.Run do
  @moduledoc """
  One run of a command (ontic.command_routines). It holds a copy of what it
  runs, so an edit never changes a run that is going on. When it ends, its
  environment is cut to the names.

  A run is open while `finished_at` is nil, and a routine has one open run at
  most. `state/1` reads the state from the columns, so no second record of it can
  drift. `trigger`, `outcome`, `tell` and `tell_kind` are plain strings: an older
  release reads a word it doesn't know in place of raising on it.

  `tell` is what became of its message: pending, sent, same (told before), home
  (it waits for the owner), failed, or nil when there was nothing to tell.
  """
  use Ontic, :schema

  @type t :: %__MODULE__{}

  @type state ::
          :waiting
          | :stopping
          | :running
          | :starting
          | :ok
          | :failed
          | :timed_out
          | :stopped
          | :interrupted
          | :missed
          | :ended

  @ends %{
    "ok" => :ok,
    "failed" => :failed,
    "timed_out" => :timed_out,
    "stopped" => :stopped,
    "interrupted" => :interrupted,
    "missed" => :missed
  }

  schema "command_runs" do
    field :routine_id, Ecto.UUID
    field :trigger, :string
    field :asked_by_agent_id, Ecto.UUID
    field :asked_by_session_id, Ecto.UUID
    field :scheduled_for, :utc_datetime_usec
    field :name, :string
    field :script, :string, redact: true
    field :folder, :string
    field :environment, :string, default: "", redact: true
    field :time_limit_minutes, :integer
    field :retries, :integer, default: 0
    field :retry_minutes, :integer, default: 5
    field :attempt, :integer, default: 1
    field :pid, :integer
    field :group_id, :integer
    field :boot_id, :string
    field :started_at, :utc_datetime_usec
    field :retry_at, :utc_datetime_usec
    field :stop_requested_at, :utc_datetime_usec
    field :stopped_by, :string
    field :slots_passed, :integer, default: 0
    field :restarts, :integer, default: 0
    field :finished_at, :utc_datetime_usec
    field :outcome, :string
    field :exit_code, :integer
    field :reason, :string
    field :last_line, :string
    field :result, :string
    field :tell, :string
    field :tell_kind, :string
    field :tell_note, :string
    field :told_at, :utc_datetime_usec
    field :tell_thread_id, Ecto.UUID
    field :tell_error, :string
    field :seen_at, :utc_datetime_usec
    timestamps()
  end

  @doc "The state of a run. `:ended` is an outcome this release doesn't know."
  @spec state(t()) :: state()
  def state(%__MODULE__{finished_at: %DateTime{}, outcome: outcome}),
    do: Map.get(@ends, outcome, :ended)

  def state(%__MODULE__{retry_at: %DateTime{}}), do: :waiting
  def state(%__MODULE__{stop_requested_at: %DateTime{}}), do: :stopping
  def state(%__MODULE__{pid: pid}) when is_integer(pid), do: :running
  def state(%__MODULE__{}), do: :starting

  @doc "Whether the run has not ended yet."
  @spec open?(t()) :: boolean()
  def open?(%__MODULE__{finished_at: finished_at}), do: is_nil(finished_at)

  @doc "The path of the run on its routine's page. The test of an unsaved draft has none, so it reads /schedules."
  @spec path(t()) :: String.t()
  def path(%__MODULE__{routine_id: nil}), do: "/schedules"

  def path(%__MODULE__{routine_id: routine_id, id: id}),
    do: "/schedules/commands/#{routine_id}?run=#{id}"

  @doc """
  The run as another machine may read it: its words name no folder and no agent, which can
  be of a domain that the link does not serve. `Ontic.CommandRoutines.Log` names the run's
  folder under a cut text, `Exec` a folder it could not use, and `stop/2` the agent that
  stopped it.
  """
  @spec unnamed(t()) :: t()
  def unnamed(%__MODULE__{result: result, reason: reason} = run) do
    result = result && String.replace(result, ~r/(\n\nCut at \d+ KB\.) [^\n]*\z/, "\\1")
    %{run | result: result, reason: reason && unnamed_reason(reason)}
  end

  defp unnamed_reason("Stopped by the owner." = reason), do: reason
  defp unnamed_reason("Stopped by " <> _name), do: "Stopped by an agent."

  defp unnamed_reason(reason) do
    cond do
      reason =~ ~r/\AThe folder .* does not exist\.\z/s -> "Its folder does not exist."
      reason =~ ~r/ is not a folder\.\z/ -> "Its folder is not a folder."
      true -> reason
    end
  end

  @doc "The message id the run's end is told under, so a repeated delivery adds nothing."
  @spec message_id(t()) :: String.t()
  def message_id(%__MODULE__{id: id}), do: "cmd-" <> id

  @doc """
  A new message id for Send again. The inbox keeps an id it has seen, even for a
  message it skipped, and drops a second one with the same id.
  """
  @spec message_id(t(), DateTime.t()) :: String.t()
  def message_id(%__MODULE__{} = run, %DateTime{} = at),
    do: "#{message_id(run)}-#{DateTime.to_unix(at)}"

  @doc "The run id in a message id of either form, or nil."
  @spec from_message_id(String.t()) :: String.t() | nil
  def from_message_id("cmd-" <> <<id::binary-size(36), _sent_again::binary>>), do: id
  def from_message_id(_other), do: nil
end
