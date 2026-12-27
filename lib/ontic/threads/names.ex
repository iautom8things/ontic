defmodule Ontic.Threads.Names do
  @moduledoc """
  Names the open threads that have a message and no title, after their first
  message (ontic.house.req.first_name). New threads get theirs as the message is
  sent (`Ontic.Threads.name_from_session/2`). This reads the older ones'
  transcripts, once at boot, off the boot's path.
  """
  import Ecto.Query, only: [from: 2]

  alias Ontic.Context.Checkpoint
  alias Ontic.{Repo, Threads}
  alias Ontic.Sessions.Session
  alias Ontic.Threads.{Said, Thread}
  alias Ontic.Tools.Conversations

  require Logger

  @doc "Runs in a task of its own, once, for the supervision tree."
  def child_spec(_opts),
    do: %{id: __MODULE__, start: {Task, :start_link, [&run/0]}, restart: :temporary}

  @spec run() :: :ok
  def run do
    untitled = from t in Thread, where: is_nil(t.title) and is_nil(t.archived_at)

    for thread <- Repo.all(untitled), text = first_message(thread) do
      case Threads.name_from_message(thread, text) do
        {:ok, %{title: title}} when is_binary(title) -> Threads.changed(thread.id)
        _kept -> Logger.warning("Thread #{thread.id} took no name from its first message")
      end
    end

    :ok
  end

  # The first message a person or an agent wrote, without what Ontic put before it.
  defp first_message(thread) do
    sessions =
      Repo.all(
        from s in Session,
          where: s.thread_id == ^thread.id and s.kind == :chat and not is_nil(s.pointer),
          order_by: [asc: s.inserted_at],
          limit: 3
      )

    Enum.find_value(sessions, &Conversations.first_message(&1, fn text -> words(text) end))
  end

  defp words(text) do
    with {_who, said} <- Said.by(text) do
      said = Checkpoint.sanitize_multiline(said)
      if said != "" and not String.starts_with?(said, "["), do: said
    end
  end
end
