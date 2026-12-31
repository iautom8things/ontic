defmodule Ontic.Bw.Opened do
  @moduledoc """
  Notices the tickets an agent opened, so the workbench of its thread can list them
  (ontic.web.threads.req.thread_info).

  `Ontic.Runtime.Session` hands it each call that completed: `bw create` in a shell, or Ontic's own
  tool. It keeps the session and the ticket's id. Title and state stay on the board.
  """
  use Ontic, :schema

  require Logger

  alias Ontic.{Activity, Repo}
  alias Ontic.Sessions.Session
  alias Ontic.Workers.Track

  schema "opened_tickets" do
    field :session_id, Ecto.UUID
    field :ticket_id, :string
    timestamps(updated_at: false)
  end

  @create ~r/^(?:\w+="?\$\(\s*|\(\s*)?(?:\w+=\S*\s+)*bw\s+(?:-C\s+\S+\s+)?create\b(?!.*\s--help\b)/
  @id "[a-z][a-z0-9_-]*-[a-z0-9]+(?:\\.[0-9]+)*"
  # What `bw create` prints: a line of words, JSON, or with --silent the id alone.
  @said Regex.compile!(~s/^(?:created (#{@id}):.*|\\s*"id":\\s*"(#{@id})",?|(#{@id}))$/, "m")
  @json Regex.compile!(~s/"id"\\s*:\\s*"(#{@id})"/)

  @doc """
  Keeps the tickets that `call` of `session` opened, beside the session, so the turn never waits
  for it and never fails with it.
  """
  @spec note(Session.t(), map() | nil) :: :ok
  def note(%Session{id: id}, %{name: name, input: %{} = input, output: output})
      when is_binary(output) do
    case ids(name, input, output) do
      [] -> :ok
      ids -> keep(id, ids)
    end
  end

  def note(_session, _call), do: :ok

  @doc "The ids of the tickets a completed call opened, and none when it is not sure."
  @spec ids(String.t(), map(), String.t()) :: [String.t()]
  def ids(name, input, output) do
    command = input["command"] || input["cmd"]

    cond do
      # A ticket on the board of another machine is not on one here.
      input["instance"] not in [nil, "", Ontic.Instances.name()] -> []
      Track.shell?(name) and is_binary(command) -> said(Track.count(command, @create), output)
      Activity.call(name, input).tool == "bw.create" -> @json |> found(output) |> Enum.take(1)
      true -> []
    end
  end

  # More ids than creates: some belong to another command.
  defp said(0, _output), do: []

  defp said(creates, output) do
    ids = found(@said, output)
    if length(ids) <= creates, do: ids, else: []
  end

  defp found(regex, output) do
    regex
    |> Regex.scan(output, capture: :all_but_first)
    |> Enum.map(&List.last/1)
    |> Enum.uniq()
  end

  defp keep(session_id, ids) do
    Task.Supervisor.start_child(Ontic.Ops.Health.Tasks, fn ->
      for id <- ids,
          do:
            Repo.insert!(%__MODULE__{session_id: session_id, ticket_id: id},
              on_conflict: :nothing,
              conflict_target: [:session_id, :ticket_id]
            )
    end)

    :ok
  end
end
