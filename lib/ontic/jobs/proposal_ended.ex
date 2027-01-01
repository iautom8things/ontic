defmodule Ontic.Jobs.ProposalEnded do
  @moduledoc """
  Tells the agent that proposed a command in a terminal that it has ended, with its exit code
  (ontic.terminals.proposals). The Hub of the terminal makes the job once the command that the
  owner ran has ended.

  The message goes where a wake for the agent's session goes (`Ontic.Watches.Deliver`): into the
  turn that runs, or it starts one. An agent that read the end already hears nothing, and neither
  does one whose thread or work is over.

  The job holds ids and the code alone, since a command can hold a key. The Hub knows the command.
  Once it is gone the message does without, and the inbox clears the message when it is read.
  """
  use Oban.Worker,
    queue: :delivery,
    max_attempts: 10,
    unique: [
      keys: [:run],
      states: [:available, :scheduled, :executing, :retryable],
      period: :infinity
    ]

  import Ecto.Query, only: [from: 2]

  require Logger

  alias Ontic.{Repo, Terminals, Watches}
  alias Ontic.Runtime.Inbox
  alias Ontic.Sessions.Session
  alias Ontic.Terminals.Hub
  alias Ontic.Watches.{Deliver, Watch}

  @via "terminal.run"
  # The ten tries span about 46 minutes, as those of a worker's notice do.
  @backoffs [10, 30, 60, 120, 240, 360, 480, 600, 900]
  @shown 120

  @type ended :: %{
          terminal: Ecto.UUID.t(),
          run: String.t(),
          session: Ecto.UUID.t(),
          code: 0..255 | nil
        }

  @spec enqueue(ended()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(ended), do: ended |> new() |> Oban.insert()

  @doc "The id of the message about the end of `run`."
  @spec message_id(String.t()) :: String.t()
  def message_id(run), do: "terminal-ran-" <> run

  @impl Oban.Worker
  def backoff(%Oban.Job{attempt: attempt}), do: Enum.at(@backoffs, attempt - 1, 900)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"session" => id, "terminal" => terminal, "run" => run} = args}) do
    with {:ready, true} <- {:ready, Watches.ready?()},
         %Session{} = session <- Repo.get(Session, id),
         {:ok, {type, target_id} = target} <- Watches.target(session),
         nil <- Watches.gone(%Watch{target_type: type, target_id: target_id}),
         false <- sent?(run) or Hub.read?(terminal, run) do
      deliver(target, text(args), %{session_id: id, via: @via}, run)
    else
      {:ready, false} -> {:snooze, 5}
      _nobody_to_tell -> :ok
    end
  end

  defp deliver(target, text, from, run) do
    with {:error, reason} <- Deliver.to_target(target, text, from, message_id(run)) do
      Logger.warning("end of the proposed command #{run} not told: #{inspect(reason)}")
      if reason in [:gone, :archived, :not_found, :not_resumable], do: :ok, else: {:error, reason}
    end
  end

  # A try before this one can have reached a session that another has replaced since.
  defp sent?(run) do
    Repo.exists?(from r in Inbox.Row, where: r.message_id == ^message_id(run) and r.via == @via)
  end

  # copy: agent
  defp text(%{"terminal" => terminal, "run" => run, "code" => code}) do
    command = Hub.ended_command(terminal, run)
    which = if command, do: ": #{short(command)}", else: "."
    end_of_it = if code, do: "with exit code #{code}", else: "and the shell told no exit code"

    then_what =
      if Terminals.get(terminal),
        do: "terminal.read shows what it printed.",
        else: "The terminal is closed."

    "The command you proposed in the terminal #{terminal} has ended, #{end_of_it}#{which}\n\n#{then_what}"
  end

  defp short(command) do
    line = command |> String.trim() |> String.split("\n", parts: 2) |> hd()
    if line == command, do: cut(line), else: cut(line) <> " …"
  end

  defp cut(line), do: String.slice(line, 0, @shown)
end
