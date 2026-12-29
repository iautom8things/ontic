defmodule Ontic.Threads.Child do
  @moduledoc """
  A thread the owner opens from another one with its first message
  (ontic.runtime.session.req.child_thread): a fresh conversation under the same agent and
  project, on the picks and in the folder of the one it came from.

  Its id comes from the id of that message, so the same send repeated finds the thread that is
  there. The thread and what the caller stores with it are one transaction: there are both or
  neither.

  One session runs in a worktree at a time, so the child of a thread in a worktree gets a new
  worktree of its own on a new branch, made by `Ontic.Jobs.WorktreeCreate`.
  """
  alias Ontic.{Repo, Secrets, Threads}
  alias Ontic.Agents.Agent
  alias Ontic.Projects.Project
  alias Ontic.Threads.{Move, Thread}

  @news 400

  @typedoc """
  The conversation it is opened from: its agent, its project, its thread (nil for the agent's
  own chat) and the picks it runs on.
  """
  @type parent :: %{
          agent: Agent.t(),
          project: Project.t() | nil,
          record: Thread.t() | nil,
          picks: map()
        }

  @doc """
  Opens the thread of message `message_id` under `parent`, named after `text`. `keep` stores
  the message in the same transaction. A thread that is there already is answered as it is.
  """
  @spec open(String.t(), parent(), String.t(), (Thread.t() -> :ok | {:error, term()})) ::
          {:ok, Thread.t()} | {:error, term()}
  def open(message_id, parent, text, keep) do
    id = id(message_id)

    :global.trans(
      {{__MODULE__, id}, self()},
      fn -> Threads.get(id) || start(id, parent, news(text), keep) end,
      [node()],
      :infinity
    )
    |> case do
      %Thread{} = thread -> {:ok, thread}
      {:ok, thread} -> {:ok, named(thread, text)}
      {:error, _reason} = error -> error
    end
  end

  @doc "The thread that message `message_id` opened, or nil."
  @spec of(String.t()) :: Thread.t() | nil
  def of(message_id), do: message_id |> id() |> Threads.get()

  @doc "Whether a child of `record` works in a new worktree of its own."
  @spec own_worktree?(Thread.t() | nil) :: boolean()
  def own_worktree?(%Thread{worktree_state: state}), do: state != nil
  def own_worktree?(nil), do: false

  defp id(message_id) do
    hash = :crypto.hash(:sha256, "child:" <> message_id)
    {:ok, id} = hash |> binary_part(0, 16) |> Ecto.UUID.cast()
    id
  end

  # A blank one still says that the thread is there.
  defp news(text) do
    text = String.slice(text, 0, @news)
    if Secrets.screen(text) == :clean, do: text, else: ""
  end

  defp start(id, parent, news, keep) do
    Repo.transact(fn ->
      with {:ok, thread} <- create(id, parent, news),
           {:ok, thread} <- place(thread, parent.record),
           :ok <- keep.(thread),
           do: {:ok, thread}
    end)
  end

  defp create(id, %{agent: agent, project: project, record: record, picks: picks}, news) do
    own = %{id: id, agent_id: agent.id, started_by: :owner, parent_news: news}
    bind = Map.merge(from(agent, record), own)

    if project,
      do: Threads.create(project, picks, by: :owner, bind: bind),
      else: Threads.create_standalone(Map.put(picks, :agent, agent), by: :owner, bind: bind)
  end

  defp from(_agent, %Thread{} = record),
    do: %{
      parent_thread_id: record.id,
      folder: record.folder,
      worktree_repo: record.worktree_repo
    }

  defp from(agent, nil), do: %{opener: "chat:" <> agent.id}

  defp place(thread, record) do
    if own_worktree?(record) do
      case Threads.repo(record) do
        nil -> {:error, "This project has no git repo in its domain."}
        repo -> Threads.bind_worktree(thread, repo, Move.branch(thread))
      end
    else
      {:ok, thread}
    end
  end

  # A name that cannot be screened now comes with the next message.
  defp named(thread, text) do
    thread =
      case Threads.name_from_message(thread, text) do
        {:ok, named} -> named
        {:error, _reason} -> thread
      end

    Threads.changed(thread.id)
    thread
  end
end
